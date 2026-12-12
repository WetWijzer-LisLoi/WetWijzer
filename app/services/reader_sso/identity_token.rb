# frozen_string_literal: true

require 'jwt'

module ReaderSso
  # The private OpenID Connect clients share the account store. Only the
  # subject is needed. No email, profile, access token or refresh token.
  module IdentityToken
    module_function

    def issue(user, grant, now)
      claims = { 'iss' => ISSUER, 'sub' => user.id.to_s, 'aud' => grant.client_host,
                 'nonce' => grant.nonce, 'iat' => now.to_i, 'exp' => (now + CODE_TTL).to_i }
      JWT.encode(claims, secret(grant.client_host), 'HS256')
    end

    def valid?(token, user, host, nonce)
      return false unless CLIENTS.include?(host) && RANDOM_VALUE.match?(nonce.to_s)

      claims, = JWT.decode(token, secret(host), true, algorithm: 'HS256', iss: ISSUER, verify_iss: true,
                                                      aud: host, verify_aud: true, verify_iat: true,
                                                      required_claims: %w[iss sub aud nonce iat exp])
      claims['sub'] == user.id.to_s && ActiveSupport::SecurityUtils.secure_compare(claims['nonce'].to_s, nonce)
    rescue JWT::DecodeError
      false
    end

    def secret(host)
      Rails.application.key_generator.generate_key("reader-sso-id-token-v1:#{host}", 32)
    end
    private_class_method :secret
  end
end
