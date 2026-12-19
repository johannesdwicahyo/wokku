package lifecycle

import (
	"context"
	"errors"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/docker/docker/api/types/swarm"
)

// fakeSwarm records the write-call sequence so tests assert on exactly what
// the engine did (and, via idempotency, what it didn't).
type fakeSwarm struct {
	live         []ServiceInfo
	calls        []string // "create:<name>", "update:<name>:force=<bool>", "remove:<name>", "net:<name>"
	jobTasks     map[string][]JobTask
	logs         map[string]string
	specs        map[string]ServiceSpec     // ServiceCreate specs recorded by name, for run.go tests
	jobTasksErr  error                      // If set, JobTasks returns this error instead
	jobTasksHook func()                     // If set, called in JobTasks before returning (before jobTasksErr check)
	entrypoints  map[string][]string        // image ref -> ENTRYPOINT; missing = inspect error
	rollouts     map[string][]RolloutStatus // successive RolloutStatus answers per service; last repeats
	reason       string                     // RolloutFailureReason answer
	imageHC      map[string]bool            // image ref -> has its own HEALTHCHECK
	probeOK      bool                       // ProbeRunningTask answer
	probeLine    string
	probeErr     error
	probed       []HealthParams // ProbeRunningTask calls that reached a task
	oldTaskAt    time.Time      // CreatedAt of the running task; zero = long before
}

// ProbeRunningTask runs the real servingContainers filter over one running task.
func (f *fakeSwarm) ProbeRunningTask(ctx context.Context, name string, before time.Time, hp HealthParams) (bool, string, error) {
	var task swarm.Task
	task.CreatedAt = f.oldTaskAt
	task.Status.State = swarm.TaskStateRunning
	task.Status.ContainerStatus = &swarm.ContainerStatus{ContainerID: "old"}
	if len(servingContainers([]swarm.Task{task}, before)) == 0 {
		return false, "", errors.New("no task serving since before the rollout")
	}
	f.probed = append(f.probed, hp)
	return f.probeOK, f.probeLine, f.probeErr
}

func (f *fakeSwarm) ImageHasHealthcheck(ctx context.Context, ref string) (bool, error) {
	return f.imageHC[ref], nil
}

func (f *fakeSwarm) RolloutFailureReason(ctx context.Context, name string, since time.Time) string {
	return f.reason
}

func (f *fakeSwarm) RolloutStatus(ctx context.Context, name string) (RolloutStatus, error) {
	q := f.rollouts[name]
	if len(q) == 0 {
		return RolloutStatus{}, nil
	}
	st := q[0]
	if len(q) > 1 {
		f.rollouts[name] = q[1:]
	}
	return st, nil
}

// newFakeSwarm is the fake's constructor (run_test.go's preferred entry point
// alongside the &fakeSwarm{} literal used throughout this file).
func newFakeSwarm() *fakeSwarm { return &fakeSwarm{} }

// createdSpec returns the ServiceSpec passed to ServiceCreate for the given
// service name (run_test.go asserts against the recorded Job spec).
func (f *fakeSwarm) createdSpec(name string) ServiceSpec { return f.specs[name] }

func (f *fakeSwarm) ServiceList(ctx context.Context, appLabel string) ([]ServiceInfo, error) {
	var out []ServiceInfo
	for _, s := range f.live {
		if s.App == appLabel {
			out = append(out, s)
		}
	}
	return out, nil
}

func (f *fakeSwarm) ImageEntrypoint(ctx context.Context, ref string) ([]string, error) {
	ep, ok := f.entrypoints[ref]
	if !ok {
		return nil, errors.New("no such image")
	}
	return ep, nil
}

func (f *fakeSwarm) ServiceCreate(ctx context.Context, spec ServiceSpec) error {
	f.calls = append(f.calls, "create:"+spec.Name)
	if f.specs == nil {
		f.specs = make(map[string]ServiceSpec)
	}
	f.specs[spec.Name] = spec
	return nil
}

func (f *fakeSwarm) ServiceUpdate(ctx context.Context, name string, spec ServiceSpec, forceRestart bool) error {
	if forceRestart {
		f.calls = append(f.calls, "update:"+name+":force=true")
	} else {
		f.calls = append(f.calls, "update:"+name+":force=false")
	}
	return nil
}

func (f *fakeSwarm) ServiceRemove(ctx context.Context, name string) error {
	f.calls = append(f.calls, "remove:"+name)
	return nil
}

func (f *fakeSwarm) TaskList(ctx context.Context) ([]TaskInfo, error) { return nil, nil }

func (f *fakeSwarm) NetworkEnsureOverlay(ctx context.Context, name string) error {
	f.calls = append(f.calls, "net:"+name)
	return nil
}

func (f *fakeSwarm) ImageTagPush(ctx context.Context, localRef, registryRef string) error {
	f.calls = append(f.calls, "tagpush:"+registryRef)
	return nil
}

func (f *fakeSwarm) JobTasks(ctx context.Context, name string) ([]JobTask, error) {
	f.calls = append(f.calls, "JobTasks("+name+")")
	if f.jobTasksHook != nil {
		f.jobTasksHook()
	}
	if f.jobTasksErr != nil {
		return nil, f.jobTasksErr
	}
	return f.jobTasks[name], nil
}

func (f *fakeSwarm) ServiceLogs(ctx context.Context, name string) (string, error) {
	f.calls = append(f.calls, "ServiceLogs("+name+")")
	return f.logs[name], nil
}

// writes returns the call sequence with network-ensure noise filtered out —
// tests that care about writes-vs-no-writes assert on service ops only.
func (f *fakeSwarm) writes() []string {
	var out []string
	for _, c := range f.calls {
		if len(c) >= 4 && c[:4] == "net:" {
			continue
		}
		out = append(out, c)
	}
	return out
}

func baseParams() ConvergeParams {
	return ConvergeParams{
		App:      "blog",
		DeployID: "d1",
		ImageRef: "127.0.0.1:5000/wokku/blog:d1",
		Formation: map[string]int{
			"web":    1,
			"worker": 1,
		},
		FormationCommands: map[string]string{
			"web":    "bundle exec puma",
			"worker": "bundle exec sidekiq",
		},
		Env:           map[string]string{"RACK_ENV": "production"},
		Resources:     map[string]ProcResources{"web": {MemoryMB: 512, CPUShares: 0.5}},
		PublishedPort: 20001,
		ContainerPort: 5000,
		Networks:      []string{"wokku-services"},
	}
}

// liveFrom builds the live services that an identical prior converge would
// have produced, so "no change" tests start from a matching baseline.
func liveFrom(p ConvergeParams) []ServiceInfo {
	var out []ServiceInfo
	for proc, count := range p.Formation {
		out = append(out, ServiceInfo{
			Name:     ServiceName(p.App, proc),
			App:      p.App,
			Process:  proc,
			DeployID: p.DeployID,
			Image:    p.ImageRef,
			Replicas: count,
		})
	}
	return out
}

func TestConvergeEmptyStateCreatesPerProcess(t *testing.T) {
	f := &fakeSwarm{}
	p := baseParams()
	res, err := Converge(context.Background(), f, p)
	if err != nil {
		t.Fatal(err)
	}
	got := append([]string(nil), f.writes()...)
	sort.Strings(got)
	want := []string{"create:wokku-blog-web", "create:wokku-blog-worker"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("writes = %v, want %v", got, want)
	}
	if len(res.Created) != 2 {
		t.Fatalf("result.Created = %v, want 2 entries", res.Created)
	}
	// overlay network ensured before creating.
	if len(f.calls) == 0 || f.calls[0] != "net:wokku-services" {
		t.Fatalf("expected network ensure first, calls=%v", f.calls)
	}
}

func TestConvergeWebPublishesWorkerDoesNot(t *testing.T) {
	f := &fakeSwarm{}
	p := baseParams()
	// capture specs via a spy create
	var specs []ServiceSpec
	spy := &specSpy{fakeSwarm: f, out: &specs}
	if _, err := Converge(context.Background(), spy, p); err != nil {
		t.Fatal(err)
	}
	for _, s := range specs {
		switch s.Process {
		case "web":
			if s.PublishedPort != 20001 || s.TargetPort != 5000 {
				t.Fatalf("web must publish, got %+v", s)
			}
		case "worker":
			if s.PublishedPort != 0 || s.TargetPort != 0 {
				t.Fatalf("worker must not publish, got %+v", s)
			}
			if len(s.Command) != 3 { // bundle exec sidekiq
				t.Fatalf("worker command not split: %v", s.Command)
			}
		}
	}
}

func TestConvergeIdenticalStateIsZeroWrites(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	res, err := Converge(context.Background(), f, p)
	if err != nil {
		t.Fatal(err)
	}
	if w := f.writes(); len(w) != 0 {
		t.Fatalf("idempotent converge must not write, got %v", w)
	}
	if len(res.Created)+len(res.Updated)+len(res.Removed) != 0 {
		t.Fatalf("result should be empty, got %+v", res)
	}
}

func TestConvergeImageChangeUpdates(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	p.DeployID = "d2"
	p.ImageRef = "127.0.0.1:5000/wokku/blog:d2"
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	got := append([]string(nil), f.writes()...)
	sort.Strings(got)
	want := []string{"update:wokku-blog-web:force=false", "update:wokku-blog-worker:force=false"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("writes = %v, want %v", got, want)
	}
}

func TestConvergeCountChangeUpdatesReplicas(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	p.Formation["worker"] = 3 // scale worker only
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	if got := f.writes(); !reflect.DeepEqual(got, []string{"update:wokku-blog-worker:force=false"}) {
		t.Fatalf("only worker should update, got %v", got)
	}
}

func TestConvergeRemovedProcessRemovesService(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	delete(p.Formation, "worker")
	delete(p.FormationCommands, "worker")
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	if got := f.writes(); !reflect.DeepEqual(got, []string{"remove:wokku-blog-worker"}) {
		t.Fatalf("worker should be removed, got %v", got)
	}
}

func TestConvergeRestartForcesUpdate(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	p.Restart = true // nothing else changed
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	got := append([]string(nil), f.writes()...)
	sort.Strings(got)
	want := []string{"update:wokku-blog-web:force=true", "update:wokku-blog-worker:force=true"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("restart must force-update all, got %v", got)
	}
}

func TestConvergeEmptyFormationGuard(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	// desired formation omits web entirely while live web runs.
	delete(p.Formation, "web")
	delete(p.FormationCommands, "web")
	_, err := Converge(context.Background(), f, p)
	if !errors.Is(err, ErrFormationWouldEmpty) {
		t.Fatalf("want ErrFormationWouldEmpty, got %v", err)
	}
	if w := f.writes(); len(w) != 0 {
		t.Fatalf("guard must write nothing, got %v", w)
	}
}

func TestConvergeWebScaleToZeroIsAllowed(t *testing.T) {
	// stop/sleep sets web:0 (key present) — that is a scale, not a removal,
	// and must NOT trip the guard.
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	p.Formation["web"] = 0
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatalf("web:0 must be allowed, got %v", err)
	}
	if got := f.writes(); !reflect.DeepEqual(got, []string{"update:wokku-blog-web:force=false"}) {
		t.Fatalf("web should scale to 0 via update, got %v", got)
	}
}

func TestRemoveDeletesAllServices(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	if err := Remove(context.Background(), f, "blog"); err != nil {
		t.Fatal(err)
	}
	got := append([]string(nil), f.writes()...)
	sort.Strings(got)
	want := []string{"remove:wokku-blog-web", "remove:wokku-blog-worker"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("remove all, got %v", got)
	}
}

func TestConvergeTagFromLocalPushesBeforeServiceWrites(t *testing.T) {
	f := &fakeSwarm{}
	p := baseParams()
	p.TagFromLocal = true
	p.LocalRef = "dokku/blog:latest"
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	if len(f.calls) == 0 || f.calls[0] != "tagpush:"+p.ImageRef {
		t.Fatalf("expected tag-push before any service write, calls=%v", f.calls)
	}
}

func TestConvergeTagFromLocalFalseSkipsPush(t *testing.T) {
	f := &fakeSwarm{}
	p := baseParams()
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	for _, c := range f.calls {
		if strings.HasPrefix(c, "tagpush:") {
			t.Fatalf("tag_from_local=false must not push, calls=%v", f.calls)
		}
	}
}

// specSpy wraps fakeSwarm to capture the specs passed to ServiceCreate.
type specSpy struct {
	*fakeSwarm
	out *[]ServiceSpec
}

func (s *specSpy) ServiceCreate(ctx context.Context, spec ServiceSpec) error {
	*s.out = append(*s.out, spec)
	return s.fakeSwarm.ServiceCreate(ctx, spec)
}

func TestFakeJobTasksAndServiceLogs(t *testing.T) {
	f := &fakeSwarm{}
	f.jobTasks = map[string][]JobTask{"wokku-run-a-x": {{State: "complete", ExitCode: 0}}}
	f.logs = map[string]string{"wokku-run-a-x": "migrated\n"}
	tasks, err := f.JobTasks(context.Background(), "wokku-run-a-x")
	if err != nil || len(tasks) != 1 || tasks[0].State != "complete" {
		t.Fatalf("JobTasks: %v %v", tasks, err)
	}
	out, err := f.ServiceLogs(context.Background(), "wokku-run-a-x")
	if err != nil || out != "migrated\n" {
		t.Fatalf("ServiceLogs: %q %v", out, err)
	}
}

// --- spec-hash change detection (B6 agent batch) ---

func liveFromHashed(p ConvergeParams) []ServiceInfo {
	out := liveFrom(p)
	desired := p.serviceParams()
	for i := range out {
		out[i].SpecHash = p.specFor(out[i].Process, desired[out[i].Process], nil, false).SpecHash()
	}
	return out
}

func TestConvergeHashedIdenticalStateIsZeroWrites(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFromHashed(p)}
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	if w := f.writes(); len(w) != 0 {
		t.Fatalf("hashed idempotent converge must not write, got %v", w)
	}
}

func TestConvergeEnvOnlyChangeUpdatesWhenHashed(t *testing.T) {
	// The legacy image/replicas/deploy triple missed env/command-only changes
	// — config:set on a flagged app silently never applied.
	p := baseParams()
	f := &fakeSwarm{live: liveFromHashed(p)}
	p.Env = map[string]string{"NEW_VAR": "set-after-adopt"}
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	if len(f.writes()) == 0 {
		t.Fatal("env-only change must update hashed services, got zero writes")
	}
}

func TestConvergeEnvOnlyChangeIgnoredWithoutHash(t *testing.T) {
	// Pre-hash services (no label) keep the legacy triple until their next
	// real update — pinned so the fallback never regresses into a rotate
	// storm on agent upgrade.
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	p.Env = map[string]string{"NEW_VAR": "x"}
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	if w := f.writes(); len(w) != 0 {
		t.Fatalf("unhashed services must keep legacy detection, got %v", w)
	}
}

func TestSpecHashDeterministic(t *testing.T) {
	a := ServiceSpec{Name: "n", Env: map[string]string{"A": "1", "B": "2"}, Command: []string{"run"}}
	b := ServiceSpec{Name: "n", Env: map[string]string{"B": "2", "A": "1"}, Command: []string{"run"}}
	if a.SpecHash() != b.SpecHash() {
		t.Fatal("hash must be independent of env map insertion order")
	}
	b.Env["A"] = "changed"
	if a.SpecHash() == b.SpecHash() {
		t.Fatal("env value change must change the hash")
	}
}

// baselineSpec is a fully-populated pre-B5b ServiceSpec. Its hash is pinned so
// that adding fields for mounts/healthchecks cannot silently change the hash of
// every existing service — which would rotate all adopted apps at once on the
// first converge after an agent upgrade.
func baselineSpec() ServiceSpec {
	return ServiceSpec{
		Name: "wokku-demo-web", App: "demo", Process: "web",
		DeployID: "dep123", Image: "reg/wokku/demo:dep123",
		Command:  []string{"/bin/bash", "-l", "-c", "exec node bin/www"},
		Env:      map[string]string{"PORT": "5000", "RAILS_ENV": "production"},
		Replicas: 1, MemoryMB: 512, CPU: 0.5,
		Networks:      []string{"wokku-services"},
		PublishedPort: 20001, TargetPort: 5000,
	}
}

func TestSpecHashStableAcrossB5bFields(t *testing.T) {
	const preB5b = "fce2ae4548707d5cab2257a4c7b485f5b00c980a1b8e30cb6a80975ef2aebb38"
	if got := baselineSpec().SpecHash(); got != preB5b {
		t.Fatalf("spec hash changed for a service with no mounts/healthcheck:\n got %s\nwant %s\nthis rotates every adopted app on upgrade", got, preB5b)
	}
}

func TestSpecHashChangesWhenMountsAdded(t *testing.T) {
	s := baselineSpec()
	s.Mounts = []Mount{{Volume: "wokku-demo-data", Path: "/data"}}
	if s.SpecHash() == baselineSpec().SpecHash() {
		t.Fatal("adding a mount must change the spec hash, else the change never applies")
	}
}

// Legacy params must normalize to exactly the specs the pre-B5b engine built,
// because every op already in lifecycle_ops is the old shape.
func TestServiceParamsFromLegacyShape(t *testing.T) {
	p := ConvergeParams{
		App: "demo", DeployID: "d1", ImageRef: "img:1",
		Formation:         map[string]int{"web": 2, "worker": 1},
		FormationCommands: map[string]string{"worker": "bundle exec sidekiq"},
		Env:               map[string]string{"PORT": "5000"},
		Resources:         map[string]ProcResources{"web": {MemoryMB: 512, CPUShares: 0.5}},
		PublishedPort:     20001,
		ContainerPort:     5000,
	}
	got := p.serviceParams()

	if len(got) != 2 {
		t.Fatalf("want 2 services, got %d", len(got))
	}
	web := got["web"]
	if web.Image != "img:1" || web.Replicas != 2 || !web.Public || web.TargetPort != 5000 {
		t.Fatalf("web normalized wrong: %+v", web)
	}
	if web.MemoryMB != 512 || web.CPU != 0.5 {
		t.Fatalf("web resources lost: %+v", web)
	}
	worker := got["worker"]
	if worker.Public {
		t.Fatal("only the web process is public in the legacy shape")
	}
	if worker.Command != "bundle exec sidekiq" || worker.Image != "img:1" {
		t.Fatalf("worker normalized wrong: %+v", worker)
	}
}

// TestConvergeServicesPayloadCreatesEachEntry exercises Converge itself (not
// serviceParams in isolation) with a Services payload — the shape the control
// plane is about to emit on every converge, making this the live production
// path rather than an edge case.
func TestConvergeServicesPayloadCreatesEachEntry(t *testing.T) {
	f := &fakeSwarm{}
	var specs []ServiceSpec
	spy := &specSpy{fakeSwarm: f, out: &specs}
	p := ConvergeParams{
		App:           "demo",
		DeployID:      "d1",
		PublishedPort: 20001,
		Networks:      []string{"wokku-services"},
		Services: map[string]ServiceParams{
			"web": {
				Image: "web:1", Replicas: 1, Public: true, TargetPort: 3000,
				Mounts:      []Mount{{Volume: "wokku-demo-data", Path: "/data"}},
				Healthcheck: &Healthcheck{Test: []string{"CMD-SHELL", "curl -f localhost:3000"}, IntervalSec: 5},
			},
			"worker": {Image: "worker:1", Replicas: 2},
		},
	}
	res, err := Converge(context.Background(), spy, p)
	if err != nil {
		t.Fatal(err)
	}
	if len(res.Created) != 2 {
		t.Fatalf("want 2 created, got %v", res.Created)
	}

	byProc := make(map[string]ServiceSpec, len(specs))
	for _, s := range specs {
		byProc[s.Process] = s
	}

	web := byProc["web"]
	if web.Image != "web:1" {
		t.Fatalf("web image = %q, want web:1", web.Image)
	}
	if web.PublishedPort != 20001 || web.TargetPort != 3000 {
		t.Fatalf("public service must publish, got %+v", web)
	}
	if len(web.Mounts) != 1 || web.Mounts[0].Volume != "wokku-demo-data" {
		t.Fatalf("web mounts not carried through: %+v", web.Mounts)
	}
	if web.Healthcheck == nil || web.Healthcheck.IntervalSec != 5 {
		t.Fatalf("web healthcheck not carried through: %+v", web.Healthcheck)
	}

	worker := byProc["worker"]
	if worker.Image != "worker:1" {
		t.Fatalf("worker image = %q, want worker:1", worker.Image)
	}
	if worker.PublishedPort != 0 || worker.TargetPort != 0 {
		t.Fatalf("non-public service must not publish, got %+v", worker)
	}
}

// The new shape wins outright, and carries a per-service image.
func TestServiceParamsPrefersServicesShape(t *testing.T) {
	p := ConvergeParams{
		App: "demo", ImageRef: "legacy:1",
		Formation: map[string]int{"web": 9},
		Services: map[string]ServiceParams{
			"web": {Image: "web:1", Replicas: 1, Public: true, TargetPort: 3000},
			"api": {Image: "api:1", Replicas: 2},
		},
	}
	got := p.serviceParams()
	if len(got) != 2 || got["web"].Image != "web:1" || got["api"].Image != "api:1" {
		t.Fatalf("services shape not preferred: %+v", got)
	}
	if got["web"].Replicas != 1 {
		t.Fatal("legacy formation must be ignored when services is present")
	}
}

func TestConvergeNixpacksImageRunsCommandsThroughItsShell(t *testing.T) {
	p := baseParams()
	p.FormationCommands["web"] = "rails s -p $PORT"
	f := &fakeSwarm{entrypoints: map[string][]string{p.ImageRef: {"/bin/bash", "-l", "-c"}}}
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	web := f.createdSpec("wokku-blog-web")
	if web.Command != nil || !reflect.DeepEqual(web.Args, []string{"rails s -p $PORT"}) {
		t.Fatalf("web Command=%#v Args=%#v", web.Command, web.Args)
	}
}

func TestConvergeUninspectableImageKeepsExecForm(t *testing.T) {
	f := &fakeSwarm{}
	if _, err := Converge(context.Background(), f, baseParams()); err != nil {
		t.Fatal(err)
	}
	if got := f.createdSpec("wokku-blog-worker").Command; !reflect.DeepEqual(got, []string{"bundle", "exec", "sidekiq"}) {
		t.Fatalf("worker Command = %#v", got)
	}
}

func init() { rolloutPoll, rolloutGrace = time.Millisecond, 0 }

func TestConvergeFailsWhenSwarmRollsBack(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	p.DeployID = "d2"
	p.ImageRef = "127.0.0.1:5000/wokku/blog:d2"
	now := time.Now()
	f.rollouts = map[string][]RolloutStatus{"wokku-blog-web": {
		{State: "updating", StartedAt: now},
		{State: "rollback_completed", StartedAt: now, Message: "rollback completed"},
	}}
	_, err := Converge(context.Background(), f, p)
	if !errors.Is(err, ErrRolloutFailed) {
		t.Fatalf("err = %v, want ErrRolloutFailed", err)
	}
}

func rollbackErr(t *testing.T, reason string) error {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p), reason: reason}
	p.DeployID = "d2"
	p.ImageRef = "127.0.0.1:5000/wokku/blog:d2"
	now := time.Now()
	f.rollouts = map[string][]RolloutStatus{"wokku-blog-web": {{State: "rollback_completed", StartedAt: now, Message: "rollback completed"}}}
	_, err := Converge(context.Background(), f, p)
	if !errors.Is(err, ErrRolloutFailed) {
		t.Fatalf("err = %v, want ErrRolloutFailed", err)
	}
	return err
}

func TestRolloutFailureAppendsReason(t *testing.T) {
	err := rollbackErr(t, "exited with code 1")
	if !strings.HasSuffix(err.Error(), "rollback completed — reason: exited with code 1") {
		t.Fatalf("err = %q", err)
	}
	if strings.Contains(rollbackErr(t, "").Error(), "reason:") {
		t.Fatal("no reason must leave the message unchanged")
	}
}

func TestConvergeWaitsForRolloutToComplete(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	p.DeployID = "d2"
	p.ImageRef = "127.0.0.1:5000/wokku/blog:d2"
	now := time.Now()
	f.rollouts = map[string][]RolloutStatus{"wokku-blog-web": {
		{State: "updating", StartedAt: now}, {State: "updating", StartedAt: now}, {State: "completed", StartedAt: now},
	}}
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	if len(f.rollouts["wokku-blog-web"]) != 1 {
		t.Fatal("converge returned before the rollout completed")
	}
}

func TestConvergeIgnoresPreviousDeploysRollback(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	p.DeployID = "d2"
	p.ImageRef = "127.0.0.1:5000/wokku/blog:d2"
	f.rollouts = map[string][]RolloutStatus{"wokku-blog-web": {{State: "rollback_completed", StartedAt: time.Now().Add(-time.Hour)}}}
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatalf("a stale rollback must not fail this deploy: %v", err)
	}
}

func TestRollsOnlyForTaskReplacingUpdates(t *testing.T) {
	spec := ServiceSpec{Name: "s", Image: "a", Replicas: 1, Env: map[string]string{"K": "v"}}
	cur := ServiceInfo{Image: "a", Replicas: 1, SpecHash: spec.SpecHash()}
	scaled := spec
	scaled.Replicas = 3
	envChanged := spec
	envChanged.Env = map[string]string{"K": "w"}
	sleeping := cur
	sleeping.Replicas = 0
	for name, c := range map[string]struct {
		cur     ServiceInfo
		spec    ServiceSpec
		restart bool
		want    bool
	}{
		"scale only":   {cur, scaled, false, false},
		"env change":   {cur, envChanged, false, true},
		"restart":      {cur, spec, true, true},
		"wake from 0":  {sleeping, envChanged, false, false},
		"scale to 0":   {cur, ServiceSpec{Replicas: 0}, true, false},
		"legacy image": {ServiceInfo{Image: "a", Replicas: 1}, ServiceSpec{Image: "b", Replicas: 1}, false, true},
	} {
		if got := rolls(c.cur, c.spec, c.restart); got != c.want {
			t.Errorf("%s: rolls = %v, want %v", name, got, c.want)
		}
	}
}

func TestConvergeEnsuresNetworksBeforeUpdate(t *testing.T) {
	p := baseParams()
	f := &fakeSwarm{live: liveFrom(p)}
	p.DeployID = "d2"
	p.ImageRef = "127.0.0.1:5000/wokku/blog:d2"
	p.Networks = []string{"wokku-team-A"}
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	net, upd := -1, -1
	for i, c := range f.calls {
		if c == "net:wokku-team-A" && net < 0 {
			net = i
		}
		if strings.HasPrefix(c, "update:") && upd < 0 {
			upd = i
		}
	}
	if net < 0 || upd < 0 || net > upd {
		t.Fatalf("want net:wokku-team-A before first update, calls = %v", f.calls)
	}
}

// --- health-checked deploys (roadmap 3.10 item 4) ---

// Golden hashes captured from the pre-health code: a service with no health
// block must hash exactly as before, or every app on the host restarts.
func TestSpecHashUnchangedWithoutHealth(t *testing.T) {
	p := ConvergeParams{App: "shop", DeployID: "d1", PublishedPort: 30001, Networks: []string{"wokku-team-1"}}
	sp := ServiceParams{Image: "reg/shop:1", Command: "bundle exec puma", Replicas: 2,
		Env: map[string]string{"A": "1", "B": "2"}, MemoryMB: 512, CPU: 0.5, Public: true, TargetPort: 3000,
		Mounts: []Mount{{Volume: "wokku-shop-data", Path: "/data"}}}
	withProbe(t, true)
	if got := p.specFor("web", sp, nil, false).SpecHash(); got != "95dfae66dd8e904491a3f381eec84b5c56e47a03d977eb9336042e9bd0f9771a" {
		t.Fatalf("exec-form hash changed: %s", got)
	}
	if got := p.specFor("web", sp, []string{"/bin/sh", "-c"}, true).SpecHash(); got != "d482dc2436b3cb68af1cc0d0152e16d8c8decd4493891dd2d193e0f70e4d68af" {
		t.Fatalf("shell-form hash changed: %s", got)
	}
}

func withProbe(t *testing.T, installed bool) {
	t.Helper()
	old := probeInstalled
	probeInstalled = func() bool { return installed }
	t.Cleanup(func() { probeInstalled = old })
}

func healthParams(h *HealthParams) (ConvergeParams, ServiceParams) {
	return ConvergeParams{App: "a", PublishedPort: 30001},
		ServiceParams{Image: "img", Replicas: 1, Public: true, TargetPort: 3000, Health: h}
}

func TestHealthAutoBuildsExecCheck(t *testing.T) {
	withProbe(t, true)
	p, sp := healthParams(&HealthParams{Mode: "auto", Port: 3000, Host: "a.wokku.app"})
	spec := p.specFor("web", sp, nil, false)
	hc := spec.Healthcheck
	want := []string{"CMD", "/.wokku/wokku-probe", "probe", "--port", "3000", "--mode", "auto", "--host", "a.wokku.app"}
	if hc == nil || !reflect.DeepEqual(hc.Test, want) {
		t.Fatalf("test = %+v", hc)
	}
	if hc.IntervalSec != 30 || hc.TimeoutSec != 10 || hc.Retries != 3 || hc.StartPeriodSec != 300 || !spec.ProbeMount {
		t.Fatalf("timings/mount wrong: %+v mount=%v", hc, spec.ProbeMount)
	}
}

func TestHealthPathMode(t *testing.T) {
	withProbe(t, true)
	p, sp := healthParams(&HealthParams{Mode: "path", Path: "/up", Port: 3000, Host: "a.wokku.app"})
	got := p.specFor("web", sp, nil, false).Healthcheck.Test
	want := []string{"CMD", "/.wokku/wokku-probe", "probe", "--port", "3000", "--mode", "path", "--path", "/up", "--host", "a.wokku.app"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v", got)
	}
}

func TestHealthOffOrNoProbeOrNoPortSkipsCheck(t *testing.T) {
	withProbe(t, true)
	for _, h := range []*HealthParams{{Mode: "off", Port: 3000}, {Mode: "auto"}} {
		p, sp := healthParams(h)
		if s := p.specFor("web", sp, nil, false); s.Healthcheck != nil || s.ProbeMount {
			t.Fatalf("%+v: want no check, got %+v", h, s.Healthcheck)
		}
	}
	withProbe(t, false)
	p, sp := healthParams(&HealthParams{Mode: "path", Path: "/up", Port: 3000})
	if s := p.specFor("web", sp, nil, false); s.Healthcheck != nil || s.ProbeMount {
		t.Fatal("probe binary missing on host: must not ship a check that cannot run")
	}
}

func TestTemplateHealthcheckWins(t *testing.T) {
	withProbe(t, true)
	p, sp := healthParams(&HealthParams{Mode: "path", Path: "/up", Port: 3000})
	tmpl := &Healthcheck{Test: []string{"CMD-SHELL", "curl -f localhost:3000"}, IntervalSec: 10}
	sp.Healthcheck = tmpl
	spec := p.specFor("web", sp, nil, false)
	if spec.Healthcheck != tmpl || spec.ProbeMount {
		t.Fatalf("template must win: %+v mount=%v", spec.Healthcheck, spec.ProbeMount)
	}
}

func TestImageHealthcheckWinsOverAuto(t *testing.T) {
	withProbe(t, true)
	f := &fakeSwarm{imageHC: map[string]bool{"img": true}}
	p, sp := healthParams(&HealthParams{Mode: "auto", Port: 3000})
	p.Services = map[string]ServiceParams{"web": sp}
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	if s := f.createdSpec("wokku-a-web"); s.Healthcheck != nil || s.ProbeMount {
		t.Fatalf("image HEALTHCHECK must win over auto: %+v", s.Healthcheck)
	}

	f = &fakeSwarm{imageHC: map[string]bool{"img": true}}
	sp.Health = &HealthParams{Mode: "path", Path: "/up", Port: 3000}
	p.Services = map[string]ServiceParams{"web": sp}
	if _, err := Converge(context.Background(), f, p); err != nil {
		t.Fatal(err)
	}
	if s := f.createdSpec("wokku-a-web"); s.Healthcheck == nil || !s.ProbeMount {
		t.Fatal("owner path must win over the image HEALTHCHECK")
	}
}

// ourCheckRollback: an auto-check app whose update Swarm rolled back.
func ourCheckRollback(t *testing.T, f *fakeSwarm, imageHC bool) (ConvergeParams, error) {
	t.Helper()
	withProbe(t, true)
	f.imageHC = map[string]bool{"img": imageHC}
	f.live = []ServiceInfo{{Name: "wokku-a-web", App: "a", Process: "web", Image: "old", Replicas: 1, SpecHash: "old"}}
	f.rollouts = map[string][]RolloutStatus{"wokku-a-web": {{State: "rollback_completed", StartedAt: time.Now(), Message: "rollback completed"}}}
	p, sp := healthParams(&HealthParams{Mode: "auto", Port: 3000, Host: "a.wokku.app"})
	p.Services = map[string]ServiceParams{"web": sp}
	_, err := Converge(context.Background(), f, p)
	return p, err
}

func TestRolloutFailOurCheckOldAlsoFails(t *testing.T) {
	f := &fakeSwarm{reason: ourProbeReason + "no answer on port 3000 (connection refused)", probeLine: "no answer on port 3000 (connection refused)"}
	_, err := ourCheckRollback(t, f, false)
	if !errors.Is(err, ErrHealthCheckUnsuitable) || errors.Is(err, ErrRolloutFailed) {
		t.Fatalf("err = %v, want ErrHealthCheckUnsuitable", err)
	}
	if !strings.HasPrefix(err.Error(), "wokku-a-web: ") || !strings.HasSuffix(err.Error(), " — reason: no answer on port 3000 (connection refused)") {
		t.Fatalf("message shape: %q", err)
	}
	if want := (HealthParams{Mode: "auto", Port: 3000, Host: "a.wokku.app"}); len(f.probed) != 1 || f.probed[0] != want {
		t.Fatalf("probed = %+v", f.probed)
	}
}

func TestRolloutFailOurCheckOldPasses(t *testing.T) {
	f := &fakeSwarm{reason: ourProbeReason + "no answer on port 3000 (timeout)", probeOK: true}
	_, err := ourCheckRollback(t, f, false)
	if !errors.Is(err, ErrRolloutFailed) || errors.Is(err, ErrHealthCheckUnsuitable) {
		t.Fatalf("err = %v, want ErrRolloutFailed", err)
	}
	if len(f.probed) != 1 {
		t.Fatalf("old version must be probed once, got %d", len(f.probed))
	}
}

func TestRolloutFailImageCheckNoProbe(t *testing.T) {
	f := &fakeSwarm{reason: "the app's own health check failed: boom (the image's HEALTHCHECK)"}
	_, err := ourCheckRollback(t, f, true)
	if !errors.Is(err, ErrRolloutFailed) || len(f.probed) != 0 {
		t.Fatalf("err = %v probed = %d; image HEALTHCHECK must never trigger the probe", err, len(f.probed))
	}
	// Our check mounted but the task died for another reason: no probe either.
	f = &fakeSwarm{reason: "exited with code 1"}
	if _, err = ourCheckRollback(t, f, false); !errors.Is(err, ErrRolloutFailed) || len(f.probed) != 0 {
		t.Fatalf("err = %v probed = %d", err, len(f.probed))
	}
}

func TestProbeErrorTreatedAsRolloutFailed(t *testing.T) {
	f := &fakeSwarm{reason: ourProbeReason + "no answer on port 3000 (timeout)", probeErr: errors.New("no running task")}
	if _, err := ourCheckRollback(t, f, false); !errors.Is(err, ErrRolloutFailed) || errors.Is(err, ErrHealthCheckUnsuitable) {
		t.Fatalf("err = %v, want ErrRolloutFailed", err)
	}
}

func TestRolloutFailOldTaskStartedAfterRolloutNotJudged(t *testing.T) {
	f := &fakeSwarm{reason: ourProbeReason + "no answer on port 3000 (timeout)", probeLine: "no answer on port 3000 (timeout)",
		oldTaskAt: time.Now()} // recreated by the rollback, after `since`
	_, err := ourCheckRollback(t, f, false)
	if !errors.Is(err, ErrRolloutFailed) || errors.Is(err, ErrHealthCheckUnsuitable) || len(f.probed) != 0 {
		t.Fatalf("err = %v probed = %d; a task started during the rollout must not be judged", err, len(f.probed))
	}
}

func TestServingContainers(t *testing.T) {
	since := time.Now()
	mk := func(id string, at time.Time, state swarm.TaskState) swarm.Task {
		var tk swarm.Task
		tk.CreatedAt = at
		tk.Status.State = state
		tk.Status.ContainerStatus = &swarm.ContainerStatus{ContainerID: id}
		return tk
	}
	got := servingContainers([]swarm.Task{
		mk("new", since, swarm.TaskStateRunning),
		mk("old", since.Add(-time.Hour), swarm.TaskStateRunning),
		mk("starting", since.Add(-time.Hour), swarm.TaskStateStarting),
	}, since)
	if !reflect.DeepEqual(got, []string{"old"}) {
		t.Fatalf("got %v", got)
	}
}
