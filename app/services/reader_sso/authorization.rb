# frozen_string_literal: true

module ReaderSso
  # The client keeps the verifier and destination in a host-only encrypted
  # cookie. Only the PKCE challenge and anonymous protocol fields travel to
  # the issuer. A signed request also fixes the exact registered callback.
  class Authorization
    PURPOSE = 'reader-sso-request-v1'
    attr_reader :host, :state, :nonce, :challenge, :silent

    def initialize(host:, state:, nonce:, challenge:, silent:)
      @host = host
      @state = state
      @nonce = nonce
      @challenge = challenge
      @silent = silent
    end

    def self.start(host, destination, silent:)
      verifier = SecureRandom.urlsafe_base64(32)
      state = SecureRandom.urlsafe_base64(32)
      nonce = SecureRandom.urlsafe_base64(32)
      auth = new(host: host, state: state, nonce: nonce, challenge: ReaderSso.challenge(verifier), silent: silent)
      [auth.ticket, { host: host, state: state, nonce: nonce, verifier: verifier,
                      destination: destination, silent: silent }]
    end

    def self.signer
      Rails.application.message_verifier(PURPOSE)
    end

    def ticket
      self.class.signer.generate(
        { 'client_id' => host, 'redirect_uri' => ReaderSso.callback(host), 'response_type' => 'code',
          'scope' => 'openid', 'state' => state, 'nonce' => nonce, 'code_challenge' => challenge,
          'code_challenge_method' => 'S256', 'prompt' => silent ? 'none' : nil }.compact,
        expires_in: REQUEST_TTL, purpose: PURPOSE
      )
    end

    def self.read(ticket)
      return unless ticket.is_a?(String) && ticket.bytesize.between?(1, 1800)

      data = signer.verified(ticket, purpose: PURPOSE)
      return unless data.is_a?(Hash) && CLIENTS.include?(data['client_id'])
      return if data.key?('prompt') && data['prompt'] != 'none'
      return unless data['redirect_uri'] == ReaderSso.callback(data['client_id']) &&
                    data['response_type'] == 'code' && data['scope'] == 'openid' &&
                    data['code_challenge_method'] == 'S256'
      return unless %w[state nonce code_challenge].all? { |key| data[key].is_a?(String) && RANDOM_VALUE.match?(data[key]) }

      new(host: data['client_id'], state: data['state'], nonce: data['nonce'],
          challenge: data['code_challenge'], silent: data['prompt'] == 'none')
    end

    def response(code)
      params = { state: state, iss: ISSUER }
      code ? params[:code] = code : params[:error] = 'login_required'
      "#{ReaderSso.callback(host)}?#{params.to_query}"
    end
  end
end
