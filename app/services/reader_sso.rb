# frozen_string_literal: true

# All four reader brands run in this application, with one account store.
# Only the exact production origins participate. Never use effective_host
# (locale detection), wildcard subdomains or any URL supplied by a caller.
module ReaderSso
  ISSUER_HOST = SiteBrand.canonical_domain_for('wetwijzer').freeze
  ISSUER = "https://#{ISSUER_HOST}".freeze
  CLIENTS = (SiteBrand::CANONICAL_DOMAINS.values - [ISSUER_HOST]).freeze
  REQUEST_TTL = 10.minutes
  CODE_TTL = 60.seconds
  FLOW_COOKIE = '__Host-reader-sso'
  MFA_COOKIE = '__Host-reader-sso-2fa'
  RANDOM_VALUE = /\A[A-Za-z0-9_-]{43}\z/

  module_function

  def enabled_for?(request)
    ENV['READER_SSO_ENABLED'] == '1' && request.ssl? && request.port == 443 &&
      SiteBrand::CANONICAL_DOMAINS.value?(request.host)
  end

  def issuer?(request)
    enabled_for?(request) && request.host == ISSUER_HOST
  end

  def eligible?(user)
    user&.active? && user.confirmed? && user.activatable? && !user.admin? && !user.locked? &&
      ENV.fetch('ADMIN_EMAILS', '').split(',').none? { |email| email.strip.casecmp?(user.email) }
  end

  def challenge(verifier)
    Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
  end

  def callback(host)
    raise ArgumentError unless CLIENTS.include?(host)

    "https://#{host}/reader-sso/callback"
  end
end
