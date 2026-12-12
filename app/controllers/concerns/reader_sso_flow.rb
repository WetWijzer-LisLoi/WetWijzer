# frozen_string_literal: true

# Browser state is kept out of the Rails CSRF session. The client owns the
# destination and the PKCE verifier; the issuer sees neither.
module ReaderSsoFlow
  private

  def reader_sign_in_locale(&)
    return yield unless ReaderSso.issuer?(request)

    @sso_request = if controller_name == 'two_factor'
                     pending_reader_ticket
                   else
                     params[:sso_request]
                   end
    auth = ReaderSso::Authorization.read(@sso_request)
    unless auth && !auth.silent
      @sso_request = nil
      return yield
    end

    protect_reader_response
    # Password and OTP forms need a non-null Origin for Rails CSRF checks.
    # Send the origin only, never the signed request in the login URL.
    response.headers['Referrer-Policy'] = 'strict-origin'
    @sso_client = auth.host
    I18n.with_locale(SiteBrand.locale_for(SiteBrand.resolve_host(auth.host)), &)
  end

  def reader_issuer_device
    return @reader_issuer_device if defined?(@reader_issuer_device)

    raw = UserSession.device_token(cookies.signed[:session_token])
    @reader_issuer_device = UserSession.live_device(raw, host: request.host)
  end

  # Old independent device rows were all retained for 30 days, even for
  # two-hour logins. Only a fresh sign-in establishes the actual deadline.
  def reader_renewal?
    ReaderSso.eligible?(current_user) && reader_issuer_device&.sso_family.nil?
  end

  def clear_reader_challenges
    [ReaderSso::FLOW_COOKIE, ReaderSso::MFA_COOKIE].each do |key|
      cookies.delete(key, path: '/', secure: true) if cookies[key].present?
    end
  end

  def protect_reader_response
    response.headers['Cache-Control'] = 'no-store, private'
    response.headers['Referrer-Policy'] = 'no-referrer'
    response.headers['X-Robots-Tag'] = 'noindex, nofollow'
  end

  def begin_reader_authorization(destination, silent:)
    protect_reader_response
    ticket, flow = ReaderSso::Authorization.start(request.host, destination, silent: silent)
    store_reader_cookie(ReaderSso::FLOW_COOKIE, flow, ReaderSso::REQUEST_TTL)
    redirect_to "#{ReaderSso::ISSUER}#{reader_sso_authorize_path(sso_request: ticket)}",
                allow_other_host: true, status: :see_other
  end

  def store_reader_cookie(key, value, ttl)
    cookies.encrypted[key] = { value: value, expires: ttl.from_now, path: '/', secure: true,
                               httponly: true, same_site: :lax }
  end

  # A second-factor challenge can only resume the signed request that
  # started it. No arbitrary return URL passes through the OTP form.
  def bind_reader_challenge(challenge)
    return unless @sso_request

    store_reader_cookie(ReaderSso::MFA_COOKIE, { ticket: @sso_request, binding: UserSession.digest(challenge) },
                        PendingSecondFactor::LIFETIME)
  end

  def pending_reader_ticket
    pending = cookies.encrypted[ReaderSso::MFA_COOKIE]
    challenge = cookies.encrypted[:pending_2fa_user_id]
    return unless pending.is_a?(Hash) && challenge.present?
    return unless ActiveSupport::SecurityUtils.secure_compare(pending['binding'].to_s, UserSession.digest(challenge))

    pending['ticket']
  end

  def resume_reader_authorization
    cookies.delete(ReaderSso::MFA_COOKIE, path: '/', secure: true)
    @resume_path = reader_sso_authorize_path(sso_request: @sso_request)
    return redirect_to(@resume_path, status: :see_other) if request.get? || request.head?

    # Chromium applies form-action 'self' to the entire redirect chain.
    # End the POST on this origin and start a fresh top-level navigation.
    # The single-use code is created only on that next GET.
    protect_reader_response
    render 'reader_sso/resume', layout: false
  end

  def reader_login_destination(path)
    return root_path unless path.is_a?(String) && path.bytesize <= 1024
    return path if [account_path, chatbot_path].include?(path)
    return ReaderSso::Destination.document_path(path) unless path.start_with?('/chatbot?')

    # Rebuild the public document parameters. Never store an arbitrary
    # query or fragment (a draft question can contain confidential text).
    input = URI.decode_www_form(path.delete_prefix('/chatbot?')).to_h
    chatbot_path(ChatbotLaunch.draft_tuple(input.symbolize_keys).merge(ChatbotLaunch.tuple(input) || {}))
  rescue ArgumentError
    root_path
  end
end
