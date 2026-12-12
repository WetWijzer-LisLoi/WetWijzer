# frozen_string_literal: true

class ReaderSsoController < ApplicationController
  include SuccessfulSignIn
  include ReaderSsoFlow

  # As for /login, no geo challenge in the middle of the login handshake.
  # The destination page still applies its normal policy.
  skip_before_action :enforce_geo_challenge
  prepend_before_action :require_reader_origin

  def start
    destination = ReaderSso::Destination.document_path(params[:return_to])
    return redirect_to(destination, status: :see_other) if current_user || ReaderSso.issuer?(request)
    return head :bad_request unless params[:mode] == 'switch'

    begin_reader_authorization(destination, silent: true)
  end

  def authorize
    return head :not_found unless ReaderSso.issuer?(request)

    auth = ReaderSso::Authorization.read(params[:sso_request])
    return restart unless auth
    return redirect_to(login_path(sso_request: params[:sso_request]), status: :see_other) if !auth.silent && (!current_user || reader_renewal?)

    # A legacy, suspended or admin session cannot bootstrap another site.
    code = if current_user
             device = reader_issuer_device
             ReaderSsoGrant.issue(device, auth) if device&.user_id == current_user.id
           end
    redirect_to auth.response(code), allow_other_host: true, status: :see_other
  end

  def callback
    return head :not_found unless ReaderSso::CLIENTS.include?(request.host)

    flow = cookies.encrypted[ReaderSso::FLOW_COOKIE]
    return reject_callback unless valid_callback?(flow)

    cookies.delete(ReaderSso::FLOW_COOKIE, path: '/', secure: true)
    destination = flow.fetch('destination')
    # Never replace an account that has signed in in another tab.
    if current_user
      ReaderSsoGrant.discard(params[:code])
      return redirect_to(destination, status: :see_other)
    end
    return login_unavailable(flow) if params[:error] == 'login_required'

    pair = ReaderSsoGrant.redeem(code: params[:code], host: request.host, flow: flow, request: request)
    return reject_callback unless pair

    token, expiry = pair
    publish_sign_in!(token, remember: false, expires_at: expiry)
    destination = pending_checkout_path || destination unless flow['silent']
    redirect_to destination, status: :see_other
  end

  private

  def require_reader_origin
    protect_reader_response
    return head :not_found unless ReaderSso.enabled_for?(request)

    if params.key?(:locale)
      ReaderSsoGrant.discard(params[:code]) if action_name == 'callback'
      return head :bad_request
    end

    head :no_content if request.head? || request.headers['Sec-Purpose'].to_s.include?('prefetch')
  end

  def reject_callback
    ReaderSsoGrant.discard(params[:code])
    restart
  end

  def restart
    # Leave any newer transaction intact when an older tab returns late.
    render :restart, layout: false, status: :bad_request
  end

  def valid_callback?(flow)
    return false if params.key?(:error) && (params[:error] != 'login_required' || params.key?(:code))

    flow.is_a?(Hash) && flow['host'] == request.host && params[:iss] == ReaderSso::ISSUER &&
      params[:state].is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(flow['state'].to_s, params[:state])
  end

  def login_unavailable(flow)
    # A public document remains readable when the central session has
    # expired. An explicit login can fall back to the local form.
    return redirect_to(flow['destination'], status: :see_other) if flow['silent']

    redirect_to login_path(local: '1', redirect_to: flow['destination']), status: :see_other
  end
end
