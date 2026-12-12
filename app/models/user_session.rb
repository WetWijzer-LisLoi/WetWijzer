# frozen_string_literal: true

# One signed-in device of a reader (owner, 2026-11-18): signing out on one
# device no longer signs out the others.
#
# The session cookie holds COOKIE_PREFIX plus an opaque random token; this row
# stores only its SHA-256 digest. The row is bound to the account's session
# token (users.session_token) by account_token_digest, so clearing or
# replacing that token (password or second-factor change, suspension,
# deactivation, erasure, a sign-out from a pre-2026-11-18 cookie) still ends
# every device at once. A cookie without the prefix is a pre-2026-11-18
# cookie that holds the account token itself; those stay valid until their
# own signed expiry, at most thirty days.
class UserSession < AccountRecord
  # The longest cookie ("remember me"). The signed cookie carries its own
  # expiry, which ends a two-hour session on time; this bounds the row.
  LIFETIME = 30.days
  COOKIE_PREFIX = 'd1:'
  TOKEN_BYTES = 32

  belongs_to :user

  scope :expired, -> { where(expires_at: ..Time.current) }

  class << self
    # Creates the row inside the caller's transaction and returns the cookie
    # value. The raw token exists only in that value and the cookie.
    def issue!(user, account_token, family: nil, expires_at: nil, host: nil)
      raise ArgumentError, 'account token required' if account_token.blank?
      raise ArgumentError, 'invalid session host' unless valid_binding?(family, host)

      now = Time.current
      expiry = session_expiry(user, family, expires_at, now)
      raw = SecureRandom.urlsafe_base64(TOKEN_BYTES)
      create!(user_id: user.id, token_digest: digest(raw), account_token_digest: digest(account_token),
              sso_family: family, sso_host: host, expires_at: expiry)
      purge_expired_for!(user.id, now)
      "#{COOKIE_PREFIX}#{raw}"
    end

    # The device token inside a cookie value, or nil for a pre-2026-11-18
    # cookie (which holds the account token itself).
    def device_token(cookie_value)
      value = cookie_value.to_s
      return nil unless value.start_with?(COOKIE_PREFIX)

      value.delete_prefix(COOKIE_PREFIX).presence
    end

    # The account token a device cookie stands for: nil when the row is gone
    # (signed out), expired, the account is inactive, or the account token
    # was cleared or replaced since this device signed in.
    def account_token_for(raw, now: Time.current, host: nil)
      with_live_device(raw, now, host) { |_row, token| token }
    end

    # A grant can only be issued against a device the application still accepts.
    def live_device(raw, now: Time.current, host: nil)
      with_live_device(raw, now, host) { |row, _token| row }
    end

    # All brand sessions belonging to this browser share a sign-out boundary.
    # An unlinked device still revokes only itself.
    def revoke!(raw)
      return 0 if raw.blank?

      transaction do
        row = find_by(token_digest: digest(raw))
        next 0 unless row
        next where(id: row.id).delete_all unless row.sso_family

        siblings = where(user_id: row.user_id, sso_family: row.sso_family)
        # Exchanges lock the issuing session. Wait for any in-flight exchanges,
        # then include their new sessions in a fresh DELETE statement.
        siblings.order(:id).lock.pluck(:id)
        siblings.delete_all
      end
    end

    def purge_expired!
      expired.delete_all
    end

    def digest(raw)
      Digest::SHA256.hexdigest(raw.to_s)
    end

    private

    def valid_binding?(family, host)
      family.nil? ? host.nil? : SiteBrand::CANONICAL_DOMAINS.value?(host)
    end

    def with_live_device(raw, now, host)
      return nil if raw.blank?

      row = where('expires_at > ?', now).find_by(token_digest: digest(raw))
      return nil unless row

      # A cookie signed with the same Rails secret still belongs only to the
      # exact site that issued it. Older independent sessions have no binding.
      return nil unless valid_binding?(row.sso_family, row.sso_host)
      return nil if row.sso_family && row.sso_host != host

      account_token = User.where(id: row.user_id, active: true).pick(:session_token)
      return nil if account_token.blank?
      return nil unless ActiveSupport::SecurityUtils.secure_compare(row.account_token_digest, digest(account_token))

      yield row, account_token
    end

    # A host switch cannot extend a two-hour or remembered sign-in.
    def session_expiry(user, family, expires_at, now)
      unless family.nil?
        raise ArgumentError, 'invalid session family' unless family.is_a?(String) && family.match?(/\A[0-9a-f]{64}\z/)
        raise ArgumentError, 'session family expiry required' unless expires_at

        original = where(user_id: user.id, sso_family: family).minimum(:expires_at)
        expires_at = original if original && original < expires_at
      end
      raise ArgumentError, 'expired session' if expires_at && expires_at <= now

      [expires_at, now + LIFETIME].compact.min
    end

    # Keeps one account's dead rows from piling up between daily scrubs.
    def purge_expired_for!(user_id, now)
      where(user_id: user_id, expires_at: ..now).delete_all
    end
  end
end
