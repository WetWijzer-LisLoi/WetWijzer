# frozen_string_literal: true

# Short-lived authorization code. Only its digest is stored. The three
# registered clients and the issuer run in the same Rails process, so the
# token exchange is a private method, never a public token HTTP endpoint.
class ReaderSsoGrant < AccountRecord
  belongs_to :user_session

  class << self
    def issue(device, authorization)
      return unless device&.sso_family && device.sso_host == ReaderSso::ISSUER_HOST && ReaderSso::CLIENTS.include?(authorization.host)

      device.with_lock do
        next unless device.expires_at > Time.current && valid_account?(device, device.user)

        # The device lock serializes issue and exchange. A retried ticket
        # can replace a pending code, never accumulate additional grants.
        where(user_session_id: device.id, client_host: authorization.host).delete_all
        code = SecureRandom.urlsafe_base64(32)
        create!(user_session: device, code_digest: UserSession.digest(code), client_host: authorization.host,
                challenge: authorization.challenge, state: authorization.state, nonce: authorization.nonce,
                expires_at: [ReaderSso::CODE_TTL.from_now, device.expires_at].min)
        code
      end
    rescue ActiveRecord::RecordNotFound
      nil
    end

    # A rejected callback may have gone to a different browser. Invalidate
    # the code even if the request has no usable flow cookie or client ID.
    def discard(code)
      return unless code.is_a?(String) && ReaderSso::RANDOM_VALUE.match?(code)

      where(code_digest: UserSession.digest(code)).delete_all
    end

    # Lock the issuing device before consuming its grant. A simultaneous
    # logout either wins here or revokes the newly issued sibling as well.
    def redeem(code:, host:, flow:, request:)
      return unless ReaderSso.enabled_for?(request) && request.host == host && ReaderSso::CLIENTS.include?(host)
      return unless code.is_a?(String) && ReaderSso::RANDOM_VALUE.match?(code)
      return unless flow['host'] == host && ReaderSso::RANDOM_VALUE.match?(flow['verifier'].to_s)

      grant = find_by(code_digest: UserSession.digest(code), client_host: host)
      return unless grant&.matches?(flow)

      transaction do
        user = User.lock.find_by(id: UserSession.where(id: grant.user_session_id).select(:user_id))
        device = UserSession.lock.find_by(id: grant.user_session_id)
        now = Time.current
        next unless device&.sso_family && device.sso_host == ReaderSso::ISSUER_HOST && device.expires_at > now && valid_account?(device, user)
        next unless where(id: grant.id).where('expires_at > ?', now).delete_all == 1

        # No identity assertion or account token is exposed to the browser.
        assertion = ReaderSso::IdentityToken.issue(user, grant, now)
        next unless ReaderSso::IdentityToken.valid?(assertion, user, host, flow['nonce'])

        token = UserSession.issue!(user, user.session_token, family: device.sso_family, host: host, expires_at: device.expires_at)
        AccountActivity.log(user, 'sso_login', request, site_brand: SiteBrand.resolve_request(request))
        [token, device.expires_at]
      end
    end

    private

    def valid_account?(device, user)
      ReaderSso.eligible?(user) && user.id == device.user_id && user.session_token.present? &&
        ActiveSupport::SecurityUtils.secure_compare(device.account_token_digest, UserSession.digest(user.session_token))
    end
  end

  def matches?(flow)
    expires_at > Time.current &&
      ActiveSupport::SecurityUtils.secure_compare(state, flow['state'].to_s) &&
      ActiveSupport::SecurityUtils.secure_compare(nonce, flow['nonce'].to_s) &&
      ActiveSupport::SecurityUtils.secure_compare(challenge, ReaderSso.challenge(flow['verifier']))
  end
end
