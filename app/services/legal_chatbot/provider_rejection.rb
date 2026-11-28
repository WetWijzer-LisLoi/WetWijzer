# frozen_string_literal: true

require 'json'

module LegalChatbot
  # Settlement change of 1.1.122 (owner "do it", 2026-11-28; Sol 07:54:30Z, 07:55:01Z and 10:13:36Z): a browser question
  # costs nothing when every request it wrote to the selected generation model was explicitly rejected by the provider
  # and nothing was delivered. Only a pre-generation rejection the provider's own documentation verifies counts; a
  # generic HTTP status is not enough (Sol 10:13:36Z). Every other answer (any other status or code, a timeout, a
  # response that was never read) is ambiguous and keeps the charge of owner policy 2026-10-18.
  module ProviderRejection
    # Azure OpenAI (read 2026-11-28): "Prompts that are classified at a filtered category and severity level return an
    # HTTP 400 error", code content_filter (concepts/content-filter); a deployment at its limit answers HTTP 429, and
    # rejected requests do not appear in the billed tokens of successfully processed requests (how-to/quota). The
    # client retries a 429 twice; each attempt is its own send.
    AZURE_REJECTED_400_CODES = %w[content_filter].freeze
    AZURE_REJECTED_STATUSES = [429].freeze
    # Bedrock InvokeModel (API reference, read 2026-11-28): the refusals it describes before any model processing, each
    # with the HTTP status the reference gives it. Sol 2026-11-28 13:23:39Z: the name and the status count only as that
    # documented pair; a name with any other status (408 with ThrottlingException) is contradictory and stays
    # ambiguous. ModelErrorException (424, "an error while processing the model"), ModelTimeoutException (408),
    # InternalServerException (500) and ServiceUnavailableException (503) are not refusals.
    BEDROCK_REJECTIONS = {
      'AccessDeniedException' => 403, 'ModelNotReadyException' => 429, 'ResourceNotFoundException' => 404,
      'ServiceQuotaExceededException' => 400, 'ThrottlingException' => 429, 'ValidationException' => 400
    }.freeze
    # Mistral: no documentation of its error statuses or codes was found, so none of its errors is a verified
    # rejection, and its log line keeps the status only.

    # The provider codes a log line may name: documented constants only. An unknown or absent code is omitted (the
    # HTTP status is always logged); no message or body text is ever logged.
    KNOWN_CODES = {
      openai: AZURE_REJECTED_400_CODES,
      bedrock: (BEDROCK_REJECTIONS.keys + %w[InternalServerException ModelErrorException ModelTimeoutException
                                             ServiceUnavailableException]).sort.freeze
    }.freeze

    # True only for a verified pre-generation rejection of this provider.
    def self.explicit?(provider, response)
      status = Integer(response.code.to_s, 10, exception: false)
      case provider
      when :openai
        AZURE_REJECTED_STATUSES.include?(status) ||
          (status == 400 && AZURE_REJECTED_400_CODES.include?(known_code(:openai, response)))
      when :bedrock
        code = known_code(:bedrock, response)
        !status.nil? && !code.nil? && BEDROCK_REJECTIONS[code] == status
      else
        false
      end
    end

    # The documented provider code of an error response, or nil: never the message, never an unrecognized value.
    def self.known_code(provider, response)
      code = case provider
             when :openai then azure_code(response)
             when :bedrock then bedrock_code(response)
             end
      code if code.is_a?(String) && KNOWN_CODES.fetch(provider, []).include?(code)
    rescue StandardError
      nil
    end

    # Azure's error body: {"error": {"code": "content_filter", ...}}.
    def self.azure_code(response)
      error = parse_object(response.body)&.fetch('error', nil)
      error.is_a?(Hash) ? error['code'] : nil
    end

    # Read in the order of the AWS SDK's JSON error handler (aws-sdk-core 3.254.1, Aws::Json::ErrorHandler#error_code):
    # the body's __type, then its code, then the x-amzn-errortype header, each cut to the name after any '#' and
    # before any ':'.
    def self.bedrock_code(response)
      json = parse_object(response.body) || {}
      raw = [json['__type'], json['code'], response['x-amzn-errortype']].find { |value| value.is_a?(String) && !value.empty? }
      raw&.split('#')&.last&.split(':')&.first
    end

    def self.parse_object(body)
      value = JSON.parse(body.to_s)
      value.is_a?(Hash) ? value : nil
    rescue JSON::ParserError
      nil
    end
    private_class_method :azure_code, :bedrock_code, :parse_object
  end
end
