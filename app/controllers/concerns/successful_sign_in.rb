# frozen_string_literal: true

# ABA-004: THE one writer for a fully successful sign-in. Password login and
# completed 2FA used to duplicate this dance line for line (token, projection
# update, cookie, activity) - two call-sites that could only drift apart.
#
# One accounts transaction owns all the database writes: session token and
# this device's UserSession row, the
# last_sign_in_* projection including the brand, and exactly one 'login'
# activity carrying the same brand. The browser cookie is set only AFTER that
# transaction commits, so a failed write can never leave a signed-in browser
# pointing at a session the database never recorded.
#
# The brand comes from request.host through SiteBrand at the moment of the
# COMPLETED authentication - for 2FA that is the successful challenge, not the
# password step. An unresolved host stores NULL on both writes and never
# blocks the sign-in; the warning is content-free by contract (no host, no
# identity).
module SuccessfulSignIn
  extend ActiveSupport::Concern

  private

  # WW-ABUSE-01: the one session writer refuses a suspended account outright;
  # its callers check first, this is the last fence.
  class SuspendedAccountSignIn < StandardError; end

  def record_successful_sign_in!(user, remember:)
    token = persist_successful_sign_in!(user, remember: remember)
    publish_sign_in!(token, remember: remember)
  end

  # The database half; returns the session cookie value (this device's
  # UserSession, created in the same transaction). A completed second factor
  # runs it inside PendingSecondFactor's completion boundary, so the fence
  # below covers password sign-in and 2FA completion alike.
  def persist_successful_sign_in!(user, remember:)
    raise SuspendedAccountSignIn, 'abuse-suspended account' unless user.activatable?

    site_brand = SiteBrand.resolve_request(request)
    Rails.logger.warn('[BRAND-ATTRIBUTION] sign-in on unresolved host; stored NULL') if site_brand.nil?

    cookie_value = nil
    AccountRecord.transaction do
      # Keeps the account's current token, and gives this device its own
      # session: the owner's other devices stay signed in, and signing out
      # here later ends only this one.
      token = user.session_token_for_sign_in!
      cookie_value = if ReaderSso.issuer?(request) && ReaderSso.eligible?(user)
                       retire_independent_reader_session(user) if @sso_request
                       UserSession.issue!(user, token, family: SecureRandom.hex(32), host: request.host,
                                                       expires_at: remember ? 30.days.from_now : 2.hours.from_now)
                     else
                       UserSession.issue!(user, token)
                     end
      user.update!(
        last_sign_in_at: Time.current,
        last_sign_in_ip: request.remote_ip,
        last_activity_at: Time.current,
        last_sign_in_brand: site_brand
      )
      AccountActivity.log(user, 'login', request, site_brand: site_brand)
    end
    cookie_value
  end

  # Retire only the independent device this login is replacing. Never
  # revoke a different device, another account, or an active linked group.
  # A failed password or pending second factor has not reached this writer.
  def retire_independent_reader_session(user)
    raw = UserSession.device_token(cookies.signed[:session_token])
    return unless raw

    UserSession.where(user_id: user.id, token_digest: UserSession.digest(raw), sso_family: nil, sso_host: nil).delete_all
  end

  # The browser half, only after the database half has committed.
  def publish_sign_in!(cookie_value, remember:, expires_at: nil)
    write_session_cookie!(cookie_value, remember: remember, expires_at: expires_at)
    # WW-SEC-12/13: signing in, to this account or another, ends any other
    # pending sign-in or 2FA enrolment this browser was holding.
    cancel_pending_sign_in!
    delete_reader_cookie(:pending_otp_secret)
  end

  # WW-SEC-12: the server-side challenge ends with its cookie, so a copy of
  # the cookie cannot finish the sign-in later. A newer challenge stays live.
  # The cancellation is durable (the accounts database); when it cannot be
  # written, it is logged, the cookie stays, and the caller learns it (false).
  def cancel_pending_sign_in!
    PendingSecondFactor.cancel(cookies.encrypted[:pending_2fa_user_id], purpose: :user)
    delete_reader_cookie(:pending_2fa_user_id)
    true
  rescue ActiveRecord::ActiveRecordError => e
    SecurityLog.warn('pending_sign_in_cancel_failed', request: request, error: e.class.name)
    false
  end

  def pending_checkout_path
    return unless cookies.signed[:pending_pro].present?

    interval = cookies.signed[:pending_pro_interval] || 'monthly'
    cookies.delete(:pending_pro)
    cookies.delete(:pending_pro_interval)
    checkout_path(tier: 'pro', interval: interval)
  end

  def write_session_cookie!(cookie_value, remember:, expires_at: nil)
    cookies.signed[:session_token] = {
      value: cookie_value,
      expires: expires_at || (remember ? 30.days.from_now : 2.hours.from_now),
      httponly: true,
      secure: Rails.env.production? || request.ssl?,
      same_site: :lax
    }
  end
end
