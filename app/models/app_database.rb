class AppDatabase < ApplicationRecord
  belongs_to :app_record
  belongs_to :database_service

  validates :app_record_id, uniqueness: { scope: :database_service_id }
  validates :alias_name, presence: true

  # A new link changes which teams use the datastore: re-attach its networks.
  # A shared tenant has no container; its parent does.
  after_create_commit do
    [ database_service_id, database_service.parent_service_id ].compact.each do |id|
      DatastoreReconcileJob.perform_later(id)
    end
  end
end
