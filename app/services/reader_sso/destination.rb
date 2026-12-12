# frozen_string_literal: true

module ReaderSso
  # The only paths that a brand switch can carry to another host. Rebuild a
  # public document identity without forwarding the current query, language,
  # search, account, chat or sign-in context. The target reader picks its
  # own language when a translation exists.
  module Destination
    module_function

    def document_path(path)
      return '/' unless path.is_a?(String) && path.bytesize <= 160 && path.ascii_only?

      case path
      when %r{\A/laws/(?:\d{4}[0-9A-Z]\d{5}|FISCONET_[1-9]\d{0,17})\z},
           %r{\A/parliamentary_work/(?:(?:vlaams|waals)/)?[1-9]\d{0,17}\z}
        path
      when %r{\A/jurisprudence/([^/]+)\z}
        reference = Regexp.last_match(1).gsub(/%3a/i, ':')
        ChatbotLaunch::REFERENCES.fetch('jurisprudence').match?(reference) ? "/jurisprudence/#{reference}" : '/'
      else
        '/'
      end
    end
  end
end
