# Keep secrets out of the self-host logs: passwords, tokens, 2FA codes
# (otp_code / otp_attempt / otp_backup_codes match :otp, the sign-in
# challenge and recovery codes post as `code`). Rails' default list + code.
Rails.application.config.filter_parameters += [
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc,
  /\Acode\z/, :code_verifier,
  /\Ahost_traffic\z/ # wokkud heartbeat per-host traffic: ~20 KB per beat, every 15 s; not secret, just log bloat
]
