# frozen_string_literal: true

# Helper for cleaning and formatting parliamentary document content.
# Addresses common PDF extraction artifacts from Belgian parliamentary documents.
# Includes bilingual content filtering (Dutch/French) using stopword heuristics
# to strip wrong-language paragraphs from interleaved bilingual PDF extractions.
module ParliamentaryHelper
  # Capitalize the first letter of a title (handles titles starting with lowercase)
  def self.capitalize_title(title)
    return title if title.blank?

    title.sub(/\A(\s*)([a-zà-ÿ])/) { "#{::Regexp.last_match(1)}#{::Regexp.last_match(2).upcase}" }
  end

  # Roll-call votes (naamstemmingen: plenary_votes and mp_votes in
  # chamber.sqlite3) come from parlement.thundr.be through
  # lib/tasks/scrape_thundr_votes.py, and that source stopped publishing.
  # Measured on production 2026-09-26: 1,278 plenary votes, all legislature
  # 55, from 2019-07-18 to 2023-07-20, and 177,297 MP votes. Legislature 55 ran
  # on to 2024, so its last months are missing, and legislature 56 has none.
  # Wherever votes are shown, the page says so (partial
  # parliamentary/_roll_call_votes_notice, key parliamentary.roll_call_votes_end).
  FIRST_LEGISLATURE_WITHOUT_ROLL_CALL_VOTES = 56

  # True for a legislature that began after the roll-call vote source stopped,
  # so an MP page for it can never show votes and shows the notice instead.
  def self.roll_call_votes_ended_for?(legislature)
    legislature.to_i >= FIRST_LEGISLATURE_WITHOUT_ROLL_CALL_VOTES
  end

  # Earlier catalogues retain the date and text in one field, without the Chamber section.
  def chamber_calendar_entries(calendar)
    calendar.to_s.strip.split(%r{;\s*(?=\d{2}/\d{2}/\d{4}\b)}).map do |line|
      date, description = line.split(/\s+/, 2)
      { date: date, description: description }
    end
  end

  def chamber_procedure_entries(dossier)
    events = JSON.parse(dossier[:procedure_events].to_s, symbolize_names: true) if dossier[:procedure_events].present?
    events = chamber_calendar_entries(dossier[:kalender]) unless events.is_a?(Array) && events.any?

    # Fiche 56K1921 describes the same urgency vote under Kalender and Incident.
    # Preserve separate votes on other dates or in different committees.
    urgency = {}
    entries = events.filter_map do |event|
      next unless event.is_a?(Hash) && event[:description].present?
      next unless event[:date].to_s.match?(%r{\A\d{2}/\d{2}/\d{4}\z})

      entry = event.merge(iso_date: event[:date].split('/').reverse.join('-'))
      subject, decision = entry[:description].split(/\s*;?\s*=+>\s*/, 2)
      if subject.to_s.strip.match?(/\A(?:STEM\. URGENTIE|STEMMING OVER (?:DE )?URGENTIE|VOTE (?:SUR (?:L['’])?)?URGENCE)\z/i)
        words = decision.to_s.strip.upcase.split('/').map(&:strip)
        outcome = if words.any? && (words - %w[AANGENOMEN ADOPTÉE ADOPTÉ]).empty?
                    :urgency_approved
                  elsif words.any? && (words - %w[VERWORPEN REJETÉE REJETÉ]).empty?
                    :urgency_rejected
                  end
        if outcome
          entry[:description] = t("parliamentary_dossier.#{outcome}")
          key = [entry[:date], entry[:section], outcome]
          next if urgency[key] && urgency[key] != entry[:kind]

          urgency[key] = entry[:kind]
        end
      end
      entry
    end
    entries.sort_by.with_index { |event, index| [event[:iso_date], index] }
  rescue JSON::ParserError
    chamber_procedure_entries(dossier.except(:procedure_events))
  end

  # Some older fiches stored the first bilingual incident marker as the dossier result.
  # A separate, matching Chamber status corroborates those short French labels.
  def chamber_recorded_outcome(dossier)
    outcome = dossier[:vote_result].to_s.strip
    case outcome.upcase
    when 'ADOPTÉE', 'ADOPTÉ'
      return unless dossier[:status].to_s.match?(/\A(?:AANGENOMEN KAMER|ADOPTÉE? CHAMBRE)\b/i)
    when 'REJETÉE', 'REJETÉ'
      return unless dossier[:status].to_s.match?(/\A(?:VERWORPEN KAMER|REJETÉE? CHAMBRE)\b/i)
    end
    outcome.presence
  end

  def chamber_bill_awaiting_outcome?(dossier, siblings, votes)
    return false if chamber_recorded_outcome(dossier)
    return false unless dossier[:status].to_s.match?(/\A(?:HANGEND|PENDANT|EN INSTANCE)\b/i)
    # The archived roll-call topic can be an amendment to this bill.
    return false if votes.any? do |vote|
      topic = vote[:title].to_s.sub(/\A\s*\d+\s+/, '')
      !topic.match?(/\A(?:aangehouden amendement|amendement|stem\. urgentie|stemming over (?:de )?urgentie|vote (?:sur (?:l['’])?)?urgence)/i)
    end

    original = siblings.find { |sibling| sibling[:document_number] == '001' }
    type = (parliamentary_document_type(original).presence if original) || dossier[:type]
    type.to_s.match?(/\b(?:wetsontwerp|wetsvoorstel|(?:projet|proposition) de loi)\b/i)
  end

  # Format MP name from "De Block Maggie" to "De Block, Maggie"
  # The DB stores names as "FamilyName FirstName" where first name is the last word.
  def self.format_mp_name(name)
    return name if name.blank?

    parts = name.strip.split(/\s+/)
    return name if parts.size <= 1

    first_name = parts.pop
    "#{parts.join(' ')}, #{first_name}"
  end

  # ── Stopword / indicator lists for language detection ──────────────────────
  # These lists power the paragraph-level language classifier.
  # A paragraph's language is determined by counting hits from each list;
  # the language with more hits wins. Ties keep the paragraph (safe default).

  # High-frequency Dutch function words and parliamentary terms
  DUTCH_INDICATORS = %w[
    het een van der den des aan bij uit voor met tot door naar
    over ook nog als maar wel niet geen werd zijn haar hun deze
    dit dat die welke wordt worden werd werden heeft hebben gehad
    moet moeten kon kunnen zal zullen zou zouden mag mogen
    artikel artikelen wet wetten wetsvoorstel wetsontwerp
    amendement amendementen verslag verslagen commissie
    kamer senaat volksvertegenwoordigers wetgeving
    zitting legislatuur vergadering stemming goedgekeurd
    aangenomen verworpen ingediend betreffende houdende
    wijziging wijzigend gewijzigd opgeheven bijlage
    tekst aangenomen stukken ontwerp voorstel advies
    memorie toelichting bespreking hoorzitting
    behandeling eerste tweede lezing samenvattend
  ].freeze

  # Preserve French contractions so Dutch "dit" in French speech does not outweigh them.
  LANGUAGE_WORD = /\b[jn]['’]ai\b|[a-zéèêëàâäùûüôöîïçæœ]+/

  # High-frequency French function words and parliamentary terms
  FRENCH_INDICATORS = %w[
    j'ai j’ai n'ai n’ai
    les des une dans par sur avec pour aux qui que sont
    ont été dans cette cette ces mais aussi plus tout tous
    peut être avoir fait leur ses nos nos entre après sous
    est sont sera seront fait avait ayant
    projet proposition loi amendement rapport commission
    chambre sénat représentants législation
    session législature séance vote approuvé adopté
    rejeté déposé concernant portant modification modifiant
    modifié abrogé annexe texte adopté documents
    exposé motifs discussion audition examen
    première deuxième lecture résumé avis
  ].freeze

  # Bilingual header patterns: NL / FR pairs that span both columns.
  # When detected, the entire line is stripped (document_type badge shows this info).
  BILINGUAL_HEADER_PATTERNS = [
    /wetsvoorstel.*proposition\s+de\s+loi/i,
    /proposition\s+de\s+loi.*wetsvoorstel/i,
    /wetsontwerp.*projet\s+de\s+loi/i,
    /projet\s+de\s+loi.*wetsontwerp/i,
    /verslag.*rapport\s+fait/i,
    /rapport\s+fait.*verslag/i,
    /tekst\s+aangenomen.*texte\s+adopt[ée]/i,
    /texte\s+adopt[ée].*tekst\s+aangenomen/i,
    /amendementen.*amendements/i,
    /amendements.*amendementen/i,
    /memorie\s+van\s+toelichting.*expos[ée]\s+des\s+motifs/i,
    /expos[ée]\s+des\s+motifs.*memorie\s+van\s+toelichting/i,
    /belgische\s+kamer.*chambre\s+des\s+repr[ée]sentants/i,
    /chambre\s+des\s+repr[ée]sentants.*belgische\s+kamer/i,
    /belgische\s+senaat.*s[ée]nat\s+de\s+belgique/i,
    /s[ée]nat\s+de\s+belgique.*belgische\s+senaat/i,
    /commissie.*commission/i,
    /buitengewone\s+zitting.*session\s+extraordinaire/i,
    /session\s+extraordinaire.*buitengewone\s+zitting/i
  ].freeze
  # Collapse spaced-out OCR text from vector-rendered PDFs.
  # Converts "K A M E R" back to "KAMER", "c h a m b r e" to "chambre".
  # Detects runs of single characters separated by exactly one space.
  # Preserves word boundaries (double spaces, numbers, punctuation).
  #
  # @param text [String] Text possibly containing spaced-out words
  # @return [String] Text with spaced words collapsed
  def collapse_spaced_text(text)
    return text if text.blank?

    # Pattern: 3+ single letters each separated by exactly one space.
    # Word boundaries: start/end of string, double space, or non-letter char.
    # This regex matches sequences like "K A M E R" or "c h a m b r e"
    # but NOT "I am a" (since those are actual separate words in context).
    text.gsub(/(?<=[^A-Za-z\u00C0-\u00FF]|^)([A-Za-z\u00C0-\u00FF]) (?:[A-Za-z\u00C0-\u00FF] ){2,}[A-Za-z\u00C0-\u00FF](?=[^A-Za-z\u00C0-\u00FF]|$)/) do |match|
      match.gsub(' ', '')
    end
  end

  # Clean a description snippet for display in index cards.
  # Now simplified since OCR artifacts are cleaned at the scraper level
  # (parl_cleanup.py + parl_ocr_pipeline.py). Only does basic
  # whitespace normalization and truncation.
  #
  # @param desc [String, nil] Content snippet from DB
  # @return [String] Cleaned description suitable for card display
  def clean_parliamentary_description(desc, target_language: nil)
    return '' if desc.blank?

    lang = target_language || (I18n.locale == :nl ? 'nl' : 'fr')

    s = ParliamentaryHelper.strip_control_characters(desc.to_s)

    # Filter bilingual content (in case any mixed-language data remains)
    s = filter_bilingual_content(s, lang)

    # Normalize whitespace
    s = s.gsub(/\s+/, ' ').strip

    # If there's a SAMENVATTING/RÉSUMÉ marker, jump straight to it
    if (sam_match = s.match(/(?:SAMENVATTING|RÉSUMÉ)\s+(.+)/i))
      return sam_match[1].strip.truncate(250)
    end

    # Strip leading dossier/doc numbers
    s = s.sub(%r{\A\d{3,5}/\d{1,5}\s*}, '')
    s = s.sub(/\ADOC\s+\d{1,3}\s*/i, '')

    # Strip "SAMENVATTING" / "RÉSUMÉ" label
    s = s.sub(/\A(?:SAMENVATTING|RÉSUMÉ)\s*/i, '')

    s = s.gsub(/\s+/, ' ').strip
    s.present? ? s.truncate(250) : ''
  end

  # Extract voting summary from parliamentary document content.
  # Parses embedded vote results (article-by-article, amendments) and
  # extracts party names and member names involved in the debate.
  #
  # @param content [String] Full document content
  # @param language [String] 'nl' or 'fr'
  # @return [Hash] { votes: [...], parties: [...], final_result: String }
  # The final result extract_voting_summary reads ("aangenomen", "verworpen", "adopté", "rejeté"), named in the
  # interface language for the voting card's heading; it showed the stored word, "Aangenomen" on lisloi.be (Sol, on
  # live 1.1.27, 19:31:47Z). Any other value is shown as it stands.
  VOTING_RESULT_LABELS = {
    adopted: { nl: 'Aangenomen', fr: 'Adopté', de: 'Angenommen', en: 'Adopted' },
    rejected: { nl: 'Verworpen', fr: 'Rejeté', de: 'Abgelehnt', en: 'Rejected' }
  }.freeze

  def voting_result_label(result, locale = I18n.locale)
    kind = case result.to_s.strip.downcase
           when 'aangenomen', 'adopté', 'adopte' then :adopted
           when 'verworpen', 'rejeté', 'rejete' then :rejected
           end
    return result.to_s.strip.capitalize unless kind

    labels = VOTING_RESULT_LABELS.fetch(kind)
    labels.fetch(locale.to_sym, labels[:nl])
  end

  def extract_voting_summary(content, language = 'nl', amendment: false, document_authors: nil)
    return nil if content.blank? && !(amendment && document_authors.present?)

    content = content.to_s
    parties = Set.new
    members = []

    signatories = if amendment && document_authors
                    document_authors.select { |person| [nil, 'author', 'co_signatory'].include?(person[:role]) }
                  elsif amendment
                    amendment_signatories(content)
                  else
                    []
                  end

    # Extract party names from "(PARTY)" patterns
    party_mentions = amendment && document_authors ? [] : content.scan(/\(([^()\r\n]{1,24})\)/)
    party_mentions.each do |match|
      # Short aliases such as LE are also ordinary words in running text.
      next unless match.first.match?(/\p{Lu}/) || %w[cd&v sp.a].include?(match.first)

      party = parliamentary_party_name(match.first)
      parties << party if party
    end

    # Extract member names with party affiliations
    # Pattern: "De heer/Mevrouw Name (PARTY)" or "M./Mme Name (PARTY)"
    if !amendment && language == 'fr'
      content.scan(%r{(?:M\.|Mme|Mlle)\s+([A-Z][a-zéèêëàâïîôùûüç]+(?:\s+[A-Z][a-zéèêëàâïîôùûüç]+)*)\s+\(([A-Z][A-Za-z\-/+&]+(?:-[A-Z]+)?)\)}i).each do |name, party|
        party = parliamentary_party_name(party)
        next if name.length > 40 || !party

        members << { name: name.squish, party: party.strip }
      end
    elsif !amendment
      content.scan(%r{(?:De\s+heer|Mevrouw|Mevr\.)\s+([A-Z][a-zéèêëàâïîôùûüç']+(?:\s+(?:Van\s+|De\s+|D')?[A-Z][a-zéèêëàâïîôùûüç']+)*)\s+\(([A-Z][A-Za-z\-/+&]+(?:-[A-Z]+)?)\)}i).each do |name, party|
        party = parliamentary_party_name(party)
        next if name.length > 40 || !party

        members << { name: name.squish, party: party.strip }
      end
    end

    # Extract article-level votes (NL)
    votes = content.scan(%r{(?:Artikel|Art\.?)\s+(\d+[a-z]?(?:/\d+)?)\s+wordt\s+(eenparig\s+aangenomen|aangenomen(?:\s+met\s+[^.]+)?|verworpen(?:\s+met\s+[^.]+)?)}i).map do |art, result|
      { type: :article, ref: "Art. #{art}", result: result.strip }
    end

    # Extract amendment votes (NL)
    content.scan(/Amendement\s+nr\.\s*(\d+)\s+wordt\s+(eenparig\s+aangenomen|aangenomen(?:\s+met\s+[^.]+)?|verworpen(?:\s+met\s+[^.]+)?)/i).each do |nr, result|
      votes << { type: :amendment, ref: "Amend. #{nr}", result: result.strip }
    end

    # Extract article-level votes (FR)
    content.scan(%r{(?:L'article|Art\.?)\s+(\d+[a-z]?(?:/\d+)?)\s+est\s+(adopté(?:\s+[^.]+)?|rejeté(?:\s+[^.]+)?)}i).each do |art, result|
      votes << { type: :article, ref: "Art. #{art}", result: result.strip }
    end

    # Extract amendment votes (FR)
    content.scan(/(?:L'amendement|Amendement)\s+n[°o]\s*(\d+)\s+est\s+(adopté(?:\s+[^.]+)?|rejeté(?:\s+[^.]+)?)/i).each do |nr, result|
      votes << { type: :amendment, ref: "Amend. #{nr}", result: result.strip }
    end

    # Determine final result
    final_result = nil
    if language == 'fr'
      if content.match?(/(?:ensemble.*est\s+adopté|texte.*est\s+adopté|adopté\s+à\s+l'unanimité)/i)
        final_result = 'adopté'
      elsif content.match?(/(?:ensemble.*est\s+rejeté|texte.*est\s+rejeté)/i)
        final_result = 'rejeté'
      end
    elsif content.match?(/(?:geheel.*aangenomen|tekst.*aangenomen|eenparig\s+aangenomen\s+door)/i)
      final_result = 'aangenomen'
    elsif content.match?(/(?:geheel.*verworpen|tekst.*verworpen)/i)
      final_result = 'verworpen'
    end

    # A name may wrap or change capitalization between mentions in the extracted text.
    members = members.uniq { |member| [member[:name].downcase, member[:party].downcase] }
    parties.merge(members.pluck(:party)).merge(signatories.pluck(:party).compact_blank)

    return nil if votes.empty? && parties.empty? && members.empty?

    {
      votes: votes,
      parties: parties.to_a.sort,
      members: members,
      signatories: signatories,
      final_result: final_result
    }
  end

  # Belgian Kamer seat distribution per legislature with party colors.
  # Used by the hemicycle SVG visualization.
  #
  # @param legislature [Integer] Legislature number (e.g., 55)
  # @param involved_parties [Array<String>] Parties mentioned in the document
  # @return [Array<Hash>] Party data with seat counts and colors
  PARTY_COLORS = {
    'PVDA-PTB' => '#8B0000', 'PVDA' => '#8B0000', 'PTB' => '#8B0000',
    'PS' => '#FF0000', 'Vooruit' => '#FF2D2D', 'sp.a' => '#FF2D2D',
    'Ecolo' => '#00A651', 'Groen' => '#83B81A', 'Ecolo-Groen' => '#4CAF50',
    'cdH' => '#FF8C00', 'Les Engagés' => '#00B2A9', 'LE' => '#00B2A9',
    'DéFI' => '#C8198C',
    'CD&V' => '#FF6600', 'cd&v' => '#FF6600',
    'Open Vld' => '#0087DC', 'MR' => '#0055A4',
    'N-VA' => '#FFD700', 'VB' => '#004A2F',
    'Anders' => '#888888'
  }.freeze

  PARTY_NAMES_BY_KEY = PARTY_COLORS.keys.index_by(&:downcase).merge('anders.' => 'Anders', 'openvld' => 'Open Vld').freeze

  def parliamentary_party_name(name)
    printed = name.squish
    PARTY_COLORS.key?(printed) ? printed : PARTY_NAMES_BY_KEY[printed.downcase]
  end

  SIGNATORY_NAME_WORD = /\p{Lu}[\p{L}\p{M}’'-]*/
  SIGNATURE_LINE = /\A(?<name>#{SIGNATORY_NAME_WORD}(?:[[:blank:]]+(?:(?:van|von|de|den|der|du|des|la|le|el|al|ten|ter)[[:blank:]]+)*#{SIGNATORY_NAME_WORD}){1,6})[[:blank:]]+\((?<party>[^()]{1,24})\)\z/

  # A standalone name and party at the end of an amendment is a signature. A
  # numbered amendment can be followed by the next amendment in the same paper.
  def amendment_signatories(content)
    sections = content.split(/^[[:blank:]]*(?:Nr\.|N[°ºo])[[:blank:]]*\d+[[:blank:]]+(?:van|de|du|des)\b/i)
    sections = sections.drop(1) if sections.length > 1
    signatures = sections.flat_map do |section|
      block = []
      section.lines.reverse_each do |line|
        next if line.blank?

        match = SIGNATURE_LINE.match(line.squish)
        break unless match && (party = parliamentary_party_name(match[:party]))

        block << { name: match[:name], party: party }
      end
      block.reverse
    end
    signatures.uniq { |person| [person[:name].downcase, person[:party]] }
  end

  def chamber_author_label(person)
    label = person[:name].dup
    label << " (#{person[:party]})" if person[:party].present?
    role = person[:role]
    return label if role.blank? || role == 'author'

    role = t("parliamentary_dossier.#{role}") if %w[co_signatory successor_author].include?(role)
    "#{label} · #{role}"
  end

  LEGISLATURE_SEATS = {
    56 => {
      'N-VA' => 23, 'VB' => 20, 'MR' => 18, 'PS' => 16,
      'Les Engagés' => 15, 'PVDA-PTB' => 15, 'Vooruit' => 13,
      'cd&v' => 11, 'Groen' => 9, 'Ecolo' => 8,
      'DéFI' => 1, 'Anders' => 1
    },
    55 => {
      'N-VA' => 25, 'VB' => 18, 'PS' => 20, 'CD&V' => 12,
      'Open Vld' => 12, 'MR' => 14, 'Vooruit' => 9,
      'Ecolo' => 13, 'Groen' => 8, 'PVDA-PTB' => 12,
      'cdH' => 5, 'DéFI' => 2
    },
    54 => {
      'N-VA' => 33, 'PS' => 23, 'CD&V' => 18, 'Open Vld' => 14,
      'MR' => 20, 'sp.a' => 13, 'Ecolo' => 6, 'Groen' => 6,
      'cdH' => 9, 'PVDA-PTB' => 2, 'DéFI' => 2, 'VB' => 3,
      'LE' => 1
    },
    53 => {
      'N-VA' => 27, 'PS' => 26, 'CD&V' => 17, 'Open Vld' => 13,
      'MR' => 18, 'sp.a' => 13, 'Ecolo' => 8, 'Groen' => 5,
      'cdH' => 9, 'VB' => 12, 'DéFI' => 2
    }
  }.freeze

  def hemicycle_party_data(legislature, involved_parties = [])
    seats = LEGISLATURE_SEATS[legislature]
    return [] unless seats

    involved_set = involved_parties.to_set(&:downcase)

    seats.map do |party, count|
      affiliations = case party
                     when 'PVDA-PTB' then %w[PVDA-PTB PVDA PTB]
                     when 'Les Engagés' then ['Les Engagés', 'LE']
                     else [party]
                     end
      # Ecolo-Groen can be named collectively. Its individual signatories
      # retain that printed affiliation and are not assigned to either party.
      group_mentioned = %w[Ecolo Groen].include?(party) && involved_set.include?('ecolo-groen')
      {
        party: party,
        seats: count,
        color: PARTY_COLORS[party] || '#888888',
        affiliations: affiliations,
        involved: group_mentioned || affiliations.any? { |name| involved_set.include?(name.downcase) }
      }
    end
  end

  # Known generic placeholder titles from the dekamer.be scraper.
  # These are web page titles, not actual document titles. "Request Rejected"
  # is the source firewall's refusal page, stored as a title on 2026-08-14.
  # Keep in step with GENERIC_PAGE_TITLES in lib/tasks/scrape_kamer.py
  # (lib/tasks/test_scrape_kamer.py fails when a Python title is missing here).
  #
  # This is the ONE list. The laws index and the chatbot's parliamentary
  # context each kept their own until 2026-09-26, and neither had "Request
  # Rejected"; both now ask generic_parl_title?. The last two spellings are
  # the ones laws/index.html.erb carried.
  GENERIC_PARL_TITLES = [
    'Opzoeken in documenten en databanken',
    'Recherche dans les documents et banques de données',
    'Search in documents and databases',
    'Request Rejected',
    'De Belgische Kamer van volksvertegenwoordigers',
    'Recherche dans les documents et bases de données',
    'Suche in Dokumenten und Datenbanken'
  ].freeze

  # True when a stored title is empty or a page title that describes the site
  # or its refusal page rather than a document. Callers show something else.
  # Senate titles hold Windows-1252 punctuation read as Latin-1, so a dash or an apostrophe is a C1 control
  # character: "NAVO \u0096 Belgische", "l\u0092occasion", "mise en \u009Cuvre" (Sol, on live 1.1.16, /parliamentary_work/112366,
  # and 16:06:12Z, 112279). Measured on production 2026-11-06: 342 titles, all Senate (313 French, 29 Dutch), with
  # 0x92 518 times, 0x96 106, 0x9C 25, 0x97 4, 0x9A 2, 0x9D 1. A C1 control is never text, so each is shown as the
  # Windows-1252 character it stands for; the five codes Windows-1252 leaves undefined are dropped. The stored
  # text is unchanged.
  WINDOWS_1252_UNDEFINED = [0x81, 0x8D, 0x8F, 0x90, 0x9D].freeze

  def self.repair_windows1252_controls(text)
    return text unless text.is_a?(String) && text.match?(/[\u0080-\u009F]/)

    text.gsub(/[\u0080-\u009F]/) do |control|
      next '' if WINDOWS_1252_UNDEFINED.include?(control.ord)

      control.ord.chr.force_encoding(Encoding::Windows_1252).encode(Encoding::UTF_8)
    end
  end

  # A control character is never text (Sol 07:02:50Z, on live 1.1.45: the result snippet of document 85755 showed four
  # U+0008 after N-VA, VB, MR and PS; on production its first 800 characters hold twelve, each after a party's
  # abbreviation in the extracted party legend). Each one (CONTROL_CHARACTERS, the set the document page drops) is
  # shown as a space, so two words it stood between stay apart; the snippet's own whitespace rule then collapses it.
  # The stored text is unchanged.
  def self.strip_control_characters(text)
    text.match?(CONTROL_CHARACTERS) ? text.gsub(CONTROL_CHARACTERS, ' ') : text
  end

  def self.generic_parl_title?(title)
    s = title.to_s.strip
    s.empty? || s.match?(%r{\ADossier\s+\d+\s*/\s*\d+\z}i) ||
      GENERIC_PARL_TITLES.any? { |g| s.casecmp?(g) }
  end

  # A legacy title repair (lib/tasks/rescrape_bad_titles.py) stored at most 200 characters: on 2026-11-08 production
  # held 7,225 Chamber and Senate titles of exactly 200 characters, against about 150 to 260 at each neighbouring
  # length, 6,899 of them without closing punctuation, mostly cut mid-word (document 46343: "... et des di"; the
  # dossier's title has 234 characters, Sol 01:12:39Z and 07:46:07Z). Such a title is shown with an ellipsis so it does
  # not read as complete; no word is guessed. The Chamber lane re-titles them from the fiche (scrape_leg56.py).
  LEGACY_TITLE_CUT = 200

  def self.legacy_cut_title?(title)
    s = title.to_s
    s.length == LEGACY_TITLE_CUT && !s.rstrip.match?(/[.)\]?!»"]\z/)
  end

  # Clean a parliamentary title for display.
  # Strips dossier number prefixes and generic placeholder titles.
  #
  # @param title [String, nil] Raw title from DB
  # @param dossier [String, nil] Dossier number for fallback
  # @param doc [Hash, nil] Full document hash for extracting title from content
  # @return [String] Cleaned title
  def clean_parliamentary_title_display(title, dossier = nil, doc: nil)
    # With the document, its own title where the stored one is not (DOCUMENT_TITLE_CORRECTIONS).
    title = ParliamentaryHelper.document_title(doc) if doc
    s = ParliamentaryHelper.repair_windows1252_controls(title.to_s).strip

    # Detect generic placeholder titles
    is_generic = ParliamentaryHelper.generic_parl_title?(s)

    if is_generic
      # Try to extract a meaningful title from the document content or type
      extracted = extract_title_from_content(doc) if doc
      return extracted if extracted.present?

      # Fall back to the document's own reference, as the /laws rows and the bookmarks name it, and the type it reads
      # as: two documents of a dossier no longer share one heading (Sol 2026-11-29 22:16:48Z: 50K1499/002 and /004 both
      # read "Dossier 1499"). parliamentary_document_type cleans the title without the document, so it does not come
      # back here. Without a document number the dossier is all there is.
      if doc && dossier.present?
        reference = parliamentary_reference(doc)
        reference = nil if reference == dossier.to_s.strip
        effective_type = parliamentary_document_type(doc).presence
        # A title, so in the language the list shows (ParliamentaryRelations.document_language).
        type_label = parliamentary_type_label(effective_type, ParliamentaryRelations.document_language) if effective_type
        return [reference, type_label].compact.join(' · ') if reference
        return "#{type_label} #{dossier}" if type_label
      end

      return "Dossier #{dossier}" if dossier.present?

      return ''
    end

    # Strip "Doc ss", "Docss", "pocs2", etc.
    s = s.sub(/\A(?:Doc\s*s{0,2}|poc\s*s?\d?|oc)\s+/i, '')

    # Strip leading dossier/doc number
    s = s.sub(%r{\A\d{1,5}/\d{1,5}\s+}, '')

    # Strip "s2 " prefix
    s = s.sub(/\As\d?\s+/i, '')

    s = s.strip
    return "Dossier #{dossier}" if s.blank?

    # A title the legacy repair cut (LEGACY_TITLE_CUT) ends with an ellipsis, so it does not read as complete.
    ParliamentaryHelper.legacy_cut_title?(title) ? "#{s}…" : s
  end

  # Extract a meaningful title from document content.
  # Looks for patterns like "WETSONTWERP tot ..." or "VOORSTEL VAN RESOLUTIE over ..."
  # in the first 500 chars of content.
  #
  # @param doc [Hash] Document hash with :description key
  # @return [String, nil] Extracted title or nil
  def extract_title_from_content(doc)
    extracted_title_and_language(doc)&.first
  end

  # The type headings a title is read from, by the language they are written in (Sol 2026-11-29 21:37:49Z). The type
  # words are the document's own heading only in capitals: a predecessor list ("Voir: Doc ... 001: Proposition de loi
  # de ...") and a citation write them in sentence case. The subject ends at a period or comma and a space, an opening
  # parenthesis, the end, or the next type heading, so a subject wrapped over two lines stays whole and the heading in
  # the other language is not joined to it.
  CONTENT_TITLE_NEXT = '(?=\s(?-i:WETSONTWERP|WETSVOORSTEL|PROJET\s+DE\s+LOI|PROPOSITION\s+DE\s+(?:LOI|R[ÉE]SOLUTION)|' \
                       'VOORSTEL\s+VAN\s+(?:RESOLUTIE|WET|BIJZONDERE\s+WET))\b)'
  CONTENT_TITLE_END = "(?:[.,]\\s|\\(|$|#{CONTENT_TITLE_NEXT})".freeze
  CONTENT_TITLE_PATTERNS = {
    'nl' => [
      /(?-i:WETSONTWERP|WETSVOORSTEL)\s+(tot|houdende|betreffende|inzake|van|de|het|strekkende)\s+(.{10,150}?)#{CONTENT_TITLE_END}/i,
      /(?-i:VOORSTEL\s+VAN\s+(?:RESOLUTIE|WET|BIJZONDERE\s+WET))\s+(over|teneinde|betreffende|tot|de|het|strekkende)\s+(.{10,150}?)#{CONTENT_TITLE_END}/i
    ],
    'fr' => [
      /(?-i:PROJET\s+DE\s+LOI|PROPOSITION\s+DE\s+LOI)\s+(modifiant|relatif|portant|visant|de|la|le|les|en)\s+(.{10,150}?)#{CONTENT_TITLE_END}/i,
      /(?-i:PROPOSITION\s+DE\s+R[ÉE]SOLUTION)\s+(visant|relative|sur|de|la|le)\s+(.{10,150}?)#{CONTENT_TITLE_END}/i
    ]
  }.freeze

  # The title a placeholder is replaced by, read from a type heading in the document's excerpt, with the language of
  # that heading; nil when the excerpt names none. The headings of the document's own language are tried first: a
  # French record whose bilingual excerpt opens with its French heading showed the Dutch one, marked French, when the
  # Dutch patterns always came first (Sol 2026-11-29 09:37:28Z).
  def extracted_title_and_language(doc)
    content = doc[:description].to_s
    return nil if content.blank?

    # Collapse spaced text first
    content = collapse_spaced_text(content)
    content = content.gsub(/[\r\n]+/, ' ').gsub(/\s+/, ' ')

    languages = doc[:language].to_s == 'fr' ? %w[fr nl] : %w[nl fr]
    languages.each do |language|
      CONTENT_TITLE_PATTERNS.fetch(language).each do |pattern|
        next unless (m = ParliamentaryHelper.own_headings(content, pattern).first)

        full_match = m[0].strip
        # Clean up: strip trailing punctuation, and the parenthesis that ends a subject before "(ingediend door ...)"
        full_match = full_match.sub(/[\s.,;:(]+\z/, '')
        # Capitalize the first letter (document type names like "wetsvoorstel" → "Wetsvoorstel")
        full_match = full_match[0].upcase + full_match[1..] if full_match.length > 1
        return [full_match.truncate(150), language] if full_match.length > 15
      end
    end

    nil
  end

  # Clean a jurisprudence summary for display.
  # Strips thesaurus tags like "Thesaurus CAS:", "UTU-thesaurus:", extracts "Vrije woorden:".
  #
  # @param summary [String, nil] Raw summary from DB
  # @return [String] Cleaned summary
  # truncate: false keeps the summary whole (the judgment page shows a supplied summary in its original
  # wording, Sol 2026-11-20 10:18:30Z); result cards keep the 300-character cut.
  def clean_jurisprudence_summary(summary, truncate: true)
    return '' if summary.blank?

    s = summary.to_s.strip

    # Strip ECLI metadata template noise (search form debug output from old scrapes)
    s = s.gsub(/^ecli_(?:input|prefixe|pays|cour|cour_old|annee|ordre|typedec|datedec|chambre|nosuite)\b[^\n]*/i, '')
    s = s.gsub(/^Invalid ECLI ID[^\n]*/i, '')
    s = s.gsub(/^Numéro ECLI invalide[^\n]*/i, '')
    s = s.gsub(/^LienECLI\b[^\n]*/i, '')
    s = s.gsub(/\n{2,}/, "\n").strip
    return '' if s.blank?

    # If it contains "Vrije woorden:", extract that part
    if (match = s.match(/Vrije woorden\s*:\s*(.+)/im))
      content = match[1].strip
      content = content.sub(/\s*Thesaurus\s+CAS\s*:.*\z/im, '').strip
      content = content.sub(/\s*UTU-thesaurus\s*:.*\z/im, '').strip
      return (truncate ? content.truncate(300) : content) if content.length > 10
    end

    # Strip leading thesaurus tags
    if s.match?(/\AThesaurus\s+CAS\s*:/i)
      s = s.sub(/\AThesaurus\s+CAS\s*:\s*[^\n:]+/i, '')
      s = s.sub(/\AUTU-thesaurus\s*:\s*[^\n:]+/i, '')
      s = s.strip.sub(/\A[-:, ]+/, '').strip
    end

    # Strip "Datum van uitspraak:" metadata dumps
    if s.match?(/\ADatum van uitspraak\s*:/i)
      lines = s.split("\n")
      meaningful = lines.find { |l| l.strip.length > 50 && !l.match?(/\A(Datum|Rolnummer|Kamer|woonplaats|met als)/i) }
      return (truncate ? meaningful.to_s.strip.truncate(300) : meaningful.to_s.strip) if meaningful
    end

    truncate ? s.truncate(300) : s
  end

  JURISPRUDENCE_PAGE_FOOTER = %r{\A[IVXLC]+[a-z]{0,2}\s*[-–]\s*\d[\d.]*\s*[-–]\s*\d{1,3}\s*[/\\]\s*\d{1,3}\z}
  JURISPRUDENCE_MARGIN_STAMP = /\A‡\s?(?:[A-Z]{2}-)?[A-Z\[\]^_]{9}-[A-Z\[\]^_]{0,7}‡?\z/
  # The DBRC's colleges (open item 67; Astra 2026-12-16 22:19:51Z). Their PDFs put a section's Roman number on a line
  # of its own, a blank line, then its title ("I.", "", "VOORWERP VAN DE VORDERING"): read as one heading here, or
  # the masthead never ends (503 of 2,440 live rulings rendered 20 or more kept line breaks in masthead styling). A
  # title is all capitals within 100 characters, or a capital and 60 characters at most, not ending in a full stop, a
  # comma or a semicolon ("Voorwerp van het beroep"); a lower-case line after the number is running text and stays
  # where it is. Their page footer, exactly "RvVb - 12", "RSTVB - 3", "HHC - 2" or "MHHC - 1" on a line of its own
  # (14,228 lines in 1,516 live rulings; 19 lines of other shapes, such as "RVVB - 9", stay text), is page furniture,
  # taken out before any join, so a number before a footer never takes the footer for its title (Astra 23:09:02Z).
  # No /x: extended mode would drop the literal spaces.
  DBRC_SPLIT_ROMAN_HEADING = Regexp.new('^([ \t]*[IVXLC]{1,5}\.)[ \t]*\n(?:[ \t]*\n){0,2}[ \t]*' \
                                        '(?=(?:\p{Lu}[^\n\p{Ll}]{1,98}[^,;\s]|\p{Lu}[^\n]{1,58}[^.,;\s])[ \t]*$)')
  # A lone "I." can also be a party's initial in a masked name ("mevrouw J.", "[...]", "I.", "VAN", "M.,"): a name's
  # fragment is no title (dbrc_section_title?). Titles do open with these words ("TEN GRONDE", "DE TUSSENKOMST").
  DBRC_NAME_PARTICLE = /\A(?:van|vanden|vander|de|den|der|von|du|des|la|le|ter|ten)\z/i
  DBRC_PAGE_FOOTER = /\A(?:RvVb|RSTVB|M?HHC) - \d{1,3}\z/

  # A symbol font's glyphs, which the PDF text extraction carries as the
  # private-use code points Symbol and Wingdings use (U+F020-U+F0FF), shown as
  # an empty box (ledger item 26). Read from their masked contexts in the
  # archived advice texts on 2026-10-14: U+F0B0 is the degree of "1°" and "n°"
  # (3,423 times), U+F028 U+F02A U+F029 the footnote mark "(*)", U+F0B7,
  # U+F0A7 and U+F0F0 a list's bullet at a line start, U+F05B U+F05D the
  # brackets of "[…]", U+F02D a list's dash, U+F03D, U+F0E5 and U+F0D7 a
  # formula's "=", "∑" and "×". U+F02F (25 times, "1/°"?) is left as it is.
  # Display only: the stored text keeps the code points.
  SYMBOL_FONT_GLYPHS = {
    "\uF0B0" => '°', "\uF028" => '(', "\uF029" => ')', "\uF02A" => '*',
    "\uF0B7" => '•', "\uF0A7" => '•', "\uF0F0" => '•', "\uF05B" => '[', "\uF05D" => ']',
    "\uF02D" => '-', "\uF03D" => '=', "\uF0E5" => '∑', "\uF0D7" => '×'
  }.freeze
  SYMBOL_FONT_GLYPH = Regexp.union(SYMBOL_FONT_GLYPHS.keys)

  # The block structure of a stored judgment (owner's repair request of
  # 2026-10-21, ECLI:BE:RVSCE:2024:ARR.261.348). The Council of State's
  # extraction (pdftotext in its default flow mode) breaks a justified line
  # with wide word gaps into single words with blank lines between them, sets
  # a paragraph's number and its first line apart from the rest by a blank
  # line, glues the rule under the masthead onto the first heading and wraps a
  # long heading over two lines. Every blank line became a paragraph break.
  #
  # Words that never end a sentence (NL, FR, DE, EN): a block that ends in one
  # of them continues in the next block.
  JURISPRUDENCE_CONTINUATION_WORDS = %w[
    de het een van voor met op in aan tot door bij uit naar over onder tussen tegen zonder en of maar dat die dit deze als om te ter ten
    le la les un une des du au aux et ou par pour sur dans avec sans sous entre contre que qui dont ce cette ces son sa ses leur leurs
    der das den dem ein eine einen einem einer eines und oder von zu zur zum mit für auf aus bei nach über vor im an am gegen ohne durch dass
    the a to on for and or by with at from
  ].to_set.freeze
  # A paragraph number, a list item, a footnote mark, a numbered or lettered
  # heading or a bullet opens its own block; it never continues the text before.
  JURISPRUDENCE_BLOCK_START = /\A(?:\d{1,3}[.)°]|\(\d{1,3}\)|\[\d{1,3}\]|[a-z][)°]\s|[IVXLC]+\.(?:\d+\.)?\s|[A-Z]\.\s+[[:upper:]]|[-–—•◦○➢►▪■]\s)/
  JURISPRUDENCE_SENTENCE_END = /[.!?:]["”’»)\]]*\z/
  # A paragraph's number on a line of its own: "1.", "28.", "3.1.".
  JURISPRUDENCE_PARAGRAPH_NUMBER = /\A\d{1,3}(?:\.\d{1,3})*\.\z/
  # Initials only ("C. A.,", "M.-L. W."): a name, never a heading, whatever its
  # letter. "C. A." of the bench read as section C, "P. S." as sub-section P.
  JURISPRUDENCE_INITIALS_ONLY = /\A(?:[[:upper:]]\.(?:-[[:upper:]]\.)?\s*){1,4}[,;:]?\z/
  JURISPRUDENCE_PARTY_LABEL = /\A(?:En cause(?: de)?|In\s*zake|contre|tegen|Partie intervenante|Tussenkomende partij|In der Rechtssache|In Sachen|gegen)\s*:/i
  # The Council prints the docket under its decision number. PDF extraction
  # can put both on one line or split the docket at the prefix or number.
  # Require the complete reference so party labels and prose stay untouched.
  JURISPRUDENCE_COUNCIL_REFERENCE = %r{
    \A[ \t]*
    (?:(?<decision>n[°ºor]\.?\s*\d[\d.]*\s+(?:van|du)\s+\d{1,2}(?:er|ste|de|e)?\s+\p{L}+\s+\d{4})\s+)?
    (?<docket>(?:(?:in\s+de\s+zaak|(?:en|dans)\s+l['’]affaire)\s+)?
      (?:G/)?A\.?\s*\d+(?:\.\d+)?\s*/\s*[IVXLC]+\s*[-–]\s*\d+(?:\.\d+)?\.?)[ \t]*$
  }ix
  JURISPRUDENCE_COURT_OPENER = /\A(?:Het (?:Arbitragehof|Grondwettelijk Hof|Hof)\b|wijst na beraad)/i
  JURISPRUDENCE_PARTY_END = Regexp.union(
    JURISPRUDENCE_COURT_OPENER,
    /\A(?:La Cour|Le Conseil d['’][ÉE]tat|De Raad(?: van State)?)(?:\s+(?:décide|beslist))?\s*[:,]?\z/i
  )
  # A named council can also be a party. Only a sentence with a verb
  # establishes that the court's reasoning has started.
  JURISPRUDENCE_COUNCIL_PROSE = /De\s+Raad\s+(?:voor\s+Vreemdelingenbetwistingen|van\s+State)\s+(?:heeft|miskent|wijst|oordeelt|stelt|verwerpt|beslist|acht|onderzoekt|overweegt)\b/
  # The first recital can follow the last party without any section heading.
  # Require the procedural formula, not just a court, party or initial.
  JURISPRUDENCE_RECITAL = /
    \A(?:\d{1,3}\.\s+)?(?:
      #{JURISPRUDENCE_COUNCIL_PROSE} | Vu\b | Gelet\s+op\b | Gezien\b | Overwegende\s+dat\b |
      (?:Attendu|Consid[ée]rant)\s+qu(?:e\b|['’]) |
      Het\s+cassatieberoep(?:\s*,|\s+(?:strekt|is|werd|wordt)\b) |
      Le\s+pourvoi(?:\s+en\s+cassation)?\s+est\s+dirig[ée]\b |
      Par\s+une\s+requ[êe]te\b | Nach\s+Einsicht\s+in\b | In\s+Erwägung,?\s+dass\b
    )
  /ix
  JURISPRUDENCE_BODY_TITLE = /
    \A(?:\d{1,3}(?:\.\d{1,3})*\.\s+)?(?:
      Voorwerp\s+van\s+(?:het\s+beroep|de\s+vordering) | Verloop\s+van\s+de\s+(?:procedure|rechtspleging) |
      Rechtspleging\s+voor\s+het\s+Hof | Proc[ée]dure\s+devant\s+la\s+Cour |
      Objet\s+(?:du\s+recours|de\s+la\s+requ[êe]te) | Gegenstand\s+der\s+Klage |
      Feiten | Faits | Rechtspleging | Beoordeling | Motifs | Sachverhalt | Entscheidungsgründe |
      Voorwerp | Onderwerp | Objet | Proc[ée]dure | Ontvankelijkheid | Recevabilit[ée] | Discussion |
      Ant[ée]c[ée]dents | Verloop | Middelen | Moyens | Gronden | Verfahren | Gegenstand |
      Examen | Onderzoek | Analyse | Algemene\s+opmerkingen | Observations\s+g[ée]n[ée]rales
    )\s*[:.]?\z
  /ix
  JURISPRUDENCE_CAPTION_WORDS = /
    \b(?:bijgestaan|vertegenwoordigd|advoca(?:at|ten)|woonplaats|wonende|kantoor|verzoekende\s+partij|
         repr[ée]sent[ée]e?s?|assist[ée]e?s?|avocate?s?|domicili[ée]e?s?|domicile|demeurant|partie\s+adverse|
         vertreten|wohnhaft|Rechtsanw[äa]lt\w*|griffier|greffier|kamervoorzitter|pr[ée]sident\s+de\s+chambre)\b
  /ix
  JURISPRUDENCE_ABBREVIATIONS = %w[
    art artt arr alin abr adv besch besl bijv blz cfr concl cons consid enz etc fig litt nrs pag par proc resp suppl vgl vol
    jan feb mrt apr aug sep sept okt nov dec janv févr avr juil juill oct déc
  ].to_set.freeze
  # Older reports use a semicolon between successive grounds. Opinions
  # also enumerate instructions with lowercase items such as "1° de ...".
  JURISPRUDENCE_CLAUSE_START = /\A(?:\d{1,3}[°)]|\(\d{1,3}\)|[a-z]\)|[-–—])\s+\S/
  # A closing formula may wrap, or only the paired signature labels remain.
  # Match across the blank lines without consuming any of the original lines.
  JURISPRUDENCE_ORDER_CLOSING = /
    \A\s*(?:
      Deze\s+beschikking\s+is\b[^.!?]{1,60}\b(?:uitgesproken|gegeven|gewezen)\s+te\s+Brussel\b |
      Ainsi\s+rendu\b[^.!?]{0,100}\bBruxelles, |
      De\s+griffier,?\s+De\s+(?:voorzitter|staatsraad),?[ \t]*$ |
      Le\s+greffier,?\s+Le\s+(?:président|conseiller(?:\s+d['’]État)?),?[ \t]*$
    )
  /ix
  # The closing formula that opens the signature block: what follows is the
  # bench, the date and the signatures. The Council's Dutch judgments close
  # with "Dit arrest is uitgesproken", which the formatter did not know.
  JURISPRUDENCE_SIGNATURE_OPENER = Regexp.union(
    /\AAinsi\s+(?:prononc|rendu|jug)/i,
    /\AAldus\s+(?:te\s+\S+\s+)?(?:uitgesproken|gewezen|geoordeeld)/i,
    /\A(?:Dit|Het)\s+(?:arrest|vonnis|beschikking)\s+(?:is|werd|wordt)\s+(?:uitgesproken|gewezen)/i,
    /\A(?:Le\s+présent|Cet)\s+arrêt\s+(?:a\s+été|est)\s+(?:prononcé|rendu)/i,
    /\ASo\s+verkündet/i
  )

  # A DBRC text's exact page footers out first (whole lines; form feeds are line breaks by then), then each section's
  # Roman number on its own line joins the title after it (DBRC_SPLIT_ROMAN_HEADING), unless that line is a name's
  # fragment, not a title: no word of four letters, initials only, or a run of particles alone or before an initial
  # ("VAN", "VAN M.,", "VAN VANDEN M."; Astra 2026-12-16 23:09:02Z).
  def dbrc_split_roman_headings(text)
    text = text.lines.reject { |line| line.strip.match?(DBRC_PAGE_FOOTER) }.join
    text.gsub(DBRC_SPLIT_ROMAN_HEADING) do
      match = Regexp.last_match
      dbrc_section_title?(text[match.end(0)..][/\A[^\n]*/].strip) ? "#{match[1]} " : match[0]
    end
  end

  def dbrc_section_title?(title)
    return false unless title.match?(/\p{L}{4,}/) && !title.match?(JURISPRUDENCE_INITIALS_ONLY)

    rest = title.split.drop_while { |word| word.match?(DBRC_NAME_PARTICLE) }
    !(rest.size < title.split.size && (rest.empty? || rest.first.match?(JURISPRUDENCE_INITIALS_ONLY)))
  end

  # Clean jurisprudence full text for display.
  # Strips repeating page headers, page numbers, and OCR artifacts from scanned court decisions.
  # When rich_text with [[IMG:filename|WxH]] markers is provided, renders images inline.
  #
  # @param text [String, nil] Raw full text from DB (or rich_text with image markers)
  # @param case_number [String, nil] ECLI identifier for image URL construction
  # @return [String] Cleaned full text with HTML structure (html_safe)
  def clean_jurisprudence_full_text(text, case_number: nil)
    return '' if text.blank?

    # First pass: strip form feed characters and normalize; a symbol font's
    # glyphs become the characters they draw.
    text = text.gsub("\f", "\n").gsub("\r\n", "\n").gsub(SYMBOL_FONT_GLYPH, SYMBOL_FONT_GLYPHS)
    dbrc = case_number.to_s.match?(JurisprudenceReferenceHelper::DBRC_KEY)
    text = dbrc_split_roman_headings(text) if dbrc

    lines = text.lines.map(&:rstrip)
    # A judgment that prints its own ECLI on every page: the line is furniture
    # once it recurs; named once, it stays.
    own_ecli_repeats = case_number.present? && lines.count { |l| l.strip == case_number } >= 2
    cleaned = []
    prev_blank = false
    skip_next = 0

    lines.each_with_index do |line, idx|
      # Skip lines marked for removal by lookahead
      if skip_next.positive?
        skip_next -= 1
        next
      end

      stripped = line.strip

      # Skip empty lines (but keep max 1 blank line between paragraphs)
      if stripped.empty?
        cleaned << '' unless prev_blank
        prev_blank = true
        next
      end
      prev_blank = false

      # A rule of dashes the extraction glued to the next line ("-----I.
      # Voorwerp van het beroep"): the rule goes, the line stays.
      if stripped.match?(/\A[-–—=_]{5,}\s*[^-–—=_\s]/)
        stripped = stripped.sub(/\A[-–—=_]{5,}\s*/, '')
        line = stripped
      end

      # Skip repeating page headers: "Rolnummer" / "Rolnumme1" / "Rol nummer" (OCR variations)
      next if stripped.match?(/\ARol\s*numme\w*\s*\z/i)

      # Skip "rechtbank van eerste aanleg ..." / "hof van beroep ..." / "cour d'appel ..." standalone headers
      # These are page headers that repeat on every page of the scanned document
      # Handle OCR typos: "afdeli ng" (space), "afdellng", etc.
      next if stripped.match?(/\A(?:rechtbank|hof|cour|tribunal)\s+(?:van|de|du|d')\b/i) && stripped.length < 120 &&
              (stripped.match?(/afdel\w*\s*\w*g|division|section|kamer|chambre/i) ||
               lines[idx + 1]&.strip&.match?(/\A(?:Antwerpen|Brussel|Gent|Brugge|Luik|Mons|Liège|Bruxelles|Leuven|Mechelen|Hasselt|Tongeren|Dendermonde|Kortrijk|Turnhout|Ieper|Oudenaarde|Veurne|Dinant|Marche|Namur|Arlon|Neufchâteau|Eupen|Charleroi|Verviers|Bergen)/i))

      # Skip standalone city names that are part of split court headers
      # (only when preceded by a court-like line)
      if stripped.match?(/\A(?:Antwerpen|Brussel|Gent|Brugge),?\s*(?:afdeling)?\s*\z/i) &&
         cleaned.last&.strip&.match?(/rechtbank|hof|cour|tribunal/i)
        cleaned.pop # Remove the preceding court line too
        next
      end
      # "Antwerpen" standalone after "rechtbank van eerste aanleg"
      if stripped.match?(/\A(?:Antwerpen|Brussel|Gent|Brugge|Luik|Leuven),?\s*(?:afdeling)?\s*$/i) &&
         idx.positive? && lines[idx - 1]&.strip&.match?(/rechtbank|eerste\s+aanleg|hof\s+van/i)
        next
      end

      # Skip standalone page numbers: "p. 2", "p.3", "p. 10", "p.S" (OCR), "/ p. 4"
      next if stripped.match?(%r{\A[/\s]*p\.\s*\w{1,3}\s*\z}i)

      # Skip JuPortal PDF page markers: "X-18.860-6/30", "IX-10.902-1/20", "VII-7080-1/3"
      # Format: {optional-roman}-{case_ref}-{page}/{total}  (standalone line)
      next if stripped.match?(%r{\A[IVXLC]*-?[\d.]+-\d+/\d+\z})

      # The Council of State's page furniture (WW-RVSADV-01 follow-up,
      # 2026-10-13): its page footer in the spaced forms ("XIII - 1234 - 2/5",
      # an en dash, a backslash), the margin stamp printed down the right
      # margin ("‡ABCDEFGHI-JKLMNOP‡", the advice's with "LW-", sometimes cut
      # short), and the typed page number of older documents ("- 3 -").
      # Measured over production's Council judgments: the footer between the
      # paragraphs of 50,569 rows, the stamp in 4,988, the own ECLI on every
      # page in 7,613; typed page numbers in 67,069 older advice rows.
      next if stripped.match?(JURISPRUDENCE_PAGE_FOOTER)
      next if stripped.match?(JURISPRUDENCE_MARGIN_STAMP)
      next if stripped.match?(/\A-\s*\d{1,3}\s*-\z/)
      next if own_ecli_repeats && stripped == case_number

      # Skip JuPortal system noise: "ERROR JUPORTARobotRecordLienECLI", "RobotRecordLienECLI", etc.
      next if stripped.match?(/\A(?:ERROR\s+)?JUPORTA/i)
      next if stripped.match?(/\ARobotRecord/i)

      # Skip standalone chamber identifiers: "ACl kamer", "AC1 kamer", "KG kamer" (OCR mixes case)
      next if stripped.match?(/\A[A-Za-z]{1,4}\d?\s+[Kk]amer\s*\z/)
      # Also "Kamer ACl" / "Kamer AC1" standalone
      next if stripped.match?(/\A[Kk]amer\s+[A-Za-z]{1,4}\d?\s*\z/)

      # Skip standalone "Vonnisnr" / "Vonnisnummer" / "Vonnlsnr" (OCR) lines
      next if stripped.match?(/\AVonn[il]s\s*n(?:umme)?r\.?\s*\z/i)

      # Skip standalone "Vonnisnummer / Griffienummer" type headers
      next if stripped.match?(%r{\AVonnis(?:nummer)?\s*/\s*Griffie}i)

      # Skip standalone "/" lines (page separators)
      next if stripped.match?(%r{\A/\s*\z})

      # Skip lines that are just dots, dashes, equals or stars (separator lines)
      next if stripped.match?(/\A[·•\-=\s*_]{5,}\z/)

      # Skip "Repertorium nummer/ Europees" standalone header
      next if stripped.match?(/\ARepertorium\s+nummer/i)

      cleaned << line
    end

    # Consolidate excessive blank lines
    result = cleaned.join("\n")
    result.gsub!(/\n{3,}/, "\n\n")
    result.strip!

    # Second pass: fix hyphenation artifacts from PDF line breaks
    # "woon-\nplaats" -> "woonplaats", "ver-\nnietiging" -> "vernietiging"; a
    # compound cut before its conjunction ("zorgvuldigheids-\nen redelijk-
    # heidsbeginsel") keeps its hyphen.
    result.gsub!(/([a-zéèêëàâäùûüôöîïç])-\n(?!(?:en|of|et|ou|und|oder)\b)([a-zéèêëàâäùûüôöîïç])/, '\1\2')

    # Strip VIexturg page markers embedded mid-paragraph (use newline to avoid joining lines)
    result.gsub!(%r{\s*V[Il]?e?xturg\s*-\s*[\d.]+\s*-\s*\d+/\d+\s*}i, "\n")

    # Strip Roman-numeral page markers embedded inline: "IX-10.902-9/20", "VII-7080-1/3"
    result.gsub!(%r{\s*[IVXLC]+-[\d.]+-\d+/\d+\s*}, "\n")

    # Collapse spaced-out letters: "A R R Ê T" → "ARRÊT", "D É C I S I O N" → "DÉCISION"
    result.gsub!(/\b((?:[A-ZÉÈÊÀÂÙÛÔÎÇÖ]\s){2,}[A-ZÉÈÊÀÂÙÛÔÎÇÖ])\b/) { |m| m.gsub(' ', '') }

    # Convert ASCII guillemets to proper French quotation marks
    result.gsub!('<<', '«')
    result.gsub!('>>', '»')

    # A decision noun can be emphasised on its own PDF line inside a
    # sentence. Require both the preceding modifier and a lowercase continuation.
    result.gsub!(/\b(bestreden|aangevochten|betwiste)[ \t]*\n{1,2}[ \t]*(BESLISSING|BESLUIT)[ \t]*\n{1,2}[ \t]*(?=[[:lower:]]{2})/, '\1 \2 ')
    # A wrapped "De Raad" would otherwise render as a standalone heading.
    result.gsub!(/^[ \t]*#{JURISPRUDENCE_COUNCIL_PROSE}/, &:squish)

    # The blocks as the source has them: a block that continues the sentence of
    # the block before joins it, a paragraph number joins its text, a heading's
    # short wrapped tail joins the heading.
    result = reflow_jurisprudence_blocks(result)

    # Third pass: build HTML with proper paragraph wrapping and section styling
    html_parts = []
    current_para = []
    section_open = false # Track if we have an open collapsible section
    @in_bullet_list = false # Track if we have an open <ul>
    intro_mode = true # Before first heading: preserve line breaks (court info, parties)
    party_block = false
    council_order = case_number.to_s[JurisprudenceHelper::RAADVST_KEY, 1] == 'ORD'
    unsectioned_prose = false
    para_style = nil # nil = normal paragraph, :blockquote = legal reasoning block
    last_ended_colon = false # Track if previous content ended with ':' (enables dash bullets)
    signature_mode = false # After "Ainsi prononcé" / "Aldus uitgesproken": preserve line breaks, centered

    # The dispositif opens the operative part of a judgment. Both the intro
    # guard and the heading detection below go through this one lambda, so the
    # two can never drift apart - which is how "OM DIE REDENEN," slipped
    # through: the detector knew only "OM DEZE REDENEN" and required the phrase
    # to end the line, so "PAR CES MOTIFS, DECIDE:" missed it too.
    dispositif_line = lambda do |s|
      # NB: no /x here. Extended mode ignores literal spaces, which silently
      # turned "PAR CES MOTIFS" into "PARCESMOTIFS" and matched nothing.
      keyword = /\A(?:PAR\s+CES\s+MOTIFS|OM\s+D(?:IE|EZE)\s+REDENEN|DOOR\s+DEZE\s+REDENEN|AUS\s+DIESEN\s+GR(?:U|\u00dc)NDEN|DISPOSITIF|BESCHIKKEND\s+GEDEELTE|BESLUIT|BESLISSING)\b/i
      next false unless s.match?(keyword)

      # The bare phrase, with or without trailing punctuation - exactly the
      # line the old detector accepted. Anchored at both ends on purpose: a
      # PDF-wrapped continuation line "Besluit van de Vlaamse Regering" starts
      # with a keyword too, and must stay prose.
      next true if s.match?(/\A(?:#{keyword.source[2..]})\s*[,:.]?\s*\z/i)

      # Or the phrase carrying its own clause ("PAR CES MOTIFS, DECIDE:"):
      # short and shouted. Counted with a regex, not String#count - the latter
      # reads a single-quoted set literally, so accented capitals scored as
      # lowercase and the guard measured something other than what it claimed.
      letters = s.gsub(/[^[:alpha:]]/, '')
      s.length <= 80 && !letters.empty? &&
        letters.scan(/[A-Z\u00c0-\u00d6\u00d8-\u00de]/).size.to_f / letters.length > 0.7
    end

    # A line that opens a numbered section or the dispositif is a heading, not
    # a masthead line. The intro block below consumes what it claims with
    # `next`, and emit_section_heading is the only thing that clears
    # intro_mode, so an intro that swallows the first heading keeps the WHOLE
    # judgment in masthead styling. Measured 2026-09-05 across 164 sampled
    # judgments: 42.7% were stuck that way, the worst with no body paragraph at
    # all - a reader saw dim little prose with mid-document lines centred bold
    # white. Kept deliberately narrow: a bare all-caps line is NOT listed here,
    # because that is what a court name in a real masthead looks like.
    section_start = lambda do |s, next_line|
      next false if s.match?(JURISPRUDENCE_INITIALS_ONLY) # a party "C. D." in the masthead is a name

      # A party surname after a single initial can look like a Roman section.
      next false if party_block && s.match?(/\A[IVXLC]\.\s+\p{Lu}{2,}[\p{Lu}'’-]*[,;]?\z/) &&
                    !s.sub(/\A[IVXLC]\.\s+/, '').match?(JURISPRUDENCE_BODY_TITLE)
      next false if party_block && s.match?(/\A[IVXLC]\.\s+(?:(?i:de|den|der|van|von|du|des|la|le)\s+){1,3}\p{Lu}[\p{Lu}'’-]+[,;]?\z/) &&
                    (next_line.match?(JURISPRUDENCE_PARTY_LABEL) || next_line.match?(/\A(?:bijgestaan|vertegenwoordigd|assist[ée]e?s?|repr[ée]sent[ée]e?s?|vertreten)\b/i))

      s.match?(/\A[IVXLC]+\.\s+\S/) ||        # "I. OBJET", "I.\tRECHTSPLEGING"
        s.match?(/\A[IVXLC]+\.\d+\.\s+\S/) || # "V.1. Thèse de la partie requérante"
        dispositif_line.call(s)
    end

    close_list = lambda do
      if @in_bullet_list
        html_parts << '</ul>'
        @in_bullet_list = false
      end
    end

    # The paragraph so far, without closing an open list: a blank line or the
    # next item keeps a list open, so its items stay one list (each item used
    # to open a <ul> of its own).
    flush_text = lambda do
      unless current_para.empty?
        joined = if signature_mode
                   current_para.join("<br>\n")
                 elsif intro_mode
                   jurisprudence_caption_lines(current_para).join("<br>\n")
                 else
                   current_para.join(' ')
                 end
        # Italicize quoted text after joining (handles multi-line quotes)
        joined = joined.gsub(/«([^»]+)»/, '<em>«\1»</em>')
        joined = joined.gsub(/&quot;([^&]+)&quot;/, '<em>&quot;\1&quot;</em>')
        html_parts << if para_style == :blockquote
                        "<blockquote class=\"mb-3 pl-4 border-l-2 border-gray-300 dark:border-gray-600 text-gray-600 dark:text-gray-400 italic\">#{joined}</blockquote>"
                      elsif intro_mode
                        "<p class=\"mb-1 text-sm leading-relaxed text-gray-600 dark:text-gray-400\">#{joined}</p>"
                      elsif signature_mode
                        "<p class=\"mb-1 text-sm text-center text-gray-500 dark:text-gray-400\">#{joined}</p>"
                      else
                        "<p class=\"mb-3\">#{joined}</p>"
                      end
        current_para.clear
        para_style = nil
      end
    end

    flush_para = lambda do
      # Close any open bullet list before starting a paragraph
      close_list.call
      flush_text.call
    end

    close_section = lambda do
      if section_open
        html_parts << '</div></div>' # Close content div + collapse wrapper
        section_open = false
      end
    end

    last_li_plain = '' # the open list item's text, for its wrapped continuation lines
    last_li_index = nil

    chevron_svg = '<svg xmlns="http://www.w3.org/2000/svg" class="w-5 h-5 shrink-0 transition-transform text-gray-500 dark:text-gray-400" viewBox="0 0 20 20" fill="currentColor" data-collapse-target="icon"><path fill-rule="evenodd" d="M5.23 7.21a.75.75 0 011.06.02L10 10.94l3.71-3.71a.75.75 0 111.06 1.06l-4.24 4.24a.75.75 0 01-1.06 0L5.21 8.29a.75.75 0 01.02-1.08z" clip-rule="evenodd" /></svg>'

    # Lambda to emit a collapsible section heading (h3-level)
    emit_section_heading = lambda do |heading_html, css_classes|
      flush_para.call
      close_section.call
      intro_mode = false # First heading ends the intro section
      html_parts << '<div data-controller="collapse" data-collapse-expanded-value="true">'
      html_parts << '<button type="button" class="w-full flex items-center justify-between text-left focus:outline-hidden cursor-pointer" data-action="click->collapse#toggle" data-collapse-target="button" aria-expanded="true">'
      html_parts << "<h3 class=\"#{css_classes}\">#{heading_html}</h3>"
      html_parts << chevron_svg
      html_parts << '</button>'
      html_parts << '<div data-collapse-target="content" class="mt-2">'
      section_open = true
    end

    # A text whose paragraphs are one line each, as Juportal's own pages give them (a quarter of its lines or more
    # run past 160 characters, where a PDF's wrapped lines stop near 100): a line that starts a sentence after a
    # finished one is a paragraph of its own there, not the wrapped tail of the one before (Sol 08:17:34Z: paragraph
    # 18 of ARR.20261006.2N.15, "In zoverre ..." and the heading after it were welded onto it). A PDF's text keeps
    # joining its lines as before.
    all_lines = result.lines
    quoted_headings = jurisprudence_quoted_headings(all_lines)
    subheadings = jurisprudence_subheading_indices(all_lines)
    members = jurisprudence_opinion_members(all_lines) if case_number.to_s.start_with?('RVSADV:')
    opinion_prose = jurisprudence_opinion_prose(all_lines, members) if members&.any?
    text_lines = all_lines.map(&:strip).reject(&:empty?)
    long_lines = text_lines.count { |l| l.length > 160 }
    one_line_paragraphs = text_lines.size.between?(5, long_lines * 4) # five lines or more, a quarter of them long
    previous_plain = nil
    consumed_through = -1

    all_lines.each_with_index do |line, line_index|
      next if line_index <= consumed_through

      stripped = line.strip

      if stripped.empty?
        flush_text.call unless opinion_prose&.include?(line_index)
        next
      end

      # Strip VIexturg / Vlexturg page markers: "VIexturg - 21.944 - 1/34"
      next if stripped.match?(%r{\AV[Il]?e?xturg\s*-\s*[\d.]+\s*-\s*\d+/\d+}i)

      # Strip standalone page numbers: "2", "3", "4" (single digit on a line)
      next if stripped.match?(/\A\d{1,3}\z/) && stripped.length <= 3

      # Strip separator lines (dashes, dots, underscores)
      next if stripped.match?(/\A[-–=_.·•\s]{5,}\z/)

      # Strip "Print deze pagina" / "Afdrukformaat" / "Nieuwe JUPORTAL" UI artifacts
      next if stripped.match?(/\A(?:Print deze pagina|Afdrukformaat|Nieuwe JUPORTAL|Sluit Tab|Taille)/i)
      next if stripped.match?(/\A[SMLX]{1,2}\z/) # S, M, L, XL format buttons
      # "Nouvelle recherche" / "Nieuwe zoekopdracht" UI links
      next if stripped.match?(/\A(?:Nouvelle\s+recherche|Nieuwe\s+(?:JUPORTAL-)?zoekopdracht)/i)

      # Strip JuPortal system noise (ERROR, RobotRecord, page markers with Roman numerals)
      next if stripped.match?(/\A(?:ERROR\s+)?JUPORTA/i)
      next if stripped.match?(/\ARobotRecord/i)
      next if stripped.match?(%r{\A[IVXLC]*-?[\d.]+-\d+/\d+\z})
      # ECLI metadata template noise (search form debug output)
      next if stripped.match?(/\Aecli_(?:input|prefixe|pays|cour|cour_old|annee|ordre|typedec|datedec|chambre|nosuite)\b/i)
      next if stripped.match?(/\AInvalid ECLI ID/i)
      next if stripped.match?(/\ANuméro ECLI invalide/i)
      next if stripped.match?(/\ALienECLI\b/i)

      # Handle image markers: [[IMG:p7_2.jpeg|1358x722]] - both standalone and inline
      if case_number.present? && stripped.include?('[[IMG:')
        flush_para.call
        # Split line on image markers, escape text parts, render image parts
        parts = stripped.split(/(\[\[IMG:.+?\|\d+x\d+\]\])/)
        parts.each do |part|
          img_m = part.match(/\A\[\[IMG:(.+?)\|(\d+)x(\d+)\]\]\z/)
          # A file name the image route cannot carry stays escaped text.
          img_m = nil if img_m && img_m[1].include?('/')
          if img_m
            # WW-SEC-15: the case number and the file name are imported text;
            # the route helper encodes them as path segments and the whole URL
            # is escaped for the attribute, so neither can close the tag.
            img_url = ERB::Util.html_escape(jurisprudence_image_path(ecli: case_number, filename: img_m[1]))
            html_parts << "<figure class=\"my-4 text-center\"><img src=\"#{img_url}\" alt=\"\" loading=\"lazy\" class=\"inline-block h-auto rounded-lg border border-gray-200 dark:border-gray-700\" style=\"max-width: min(100%, #{[img_m[2].to_i, 800].min}px); max-height: 500px;\"></figure>"
          elsif part.strip.length.positive?
            html_parts << "<p class=\"mb-3\">#{ERB::Util.html_escape(part.strip)}</p>"
          end
        end
        next
      end

      escaped = ERB::Util.html_escape(stripped)

      # === INTRO SECTION FORMATTING (before first heading) ===
      # The recitals open the body of a judgment - "Vu la requete introduite le
      # ...", "Gelet op het bestreden arrest" - so the masthead is over, even in
      # the many Conseil d'Etat judgments that carry no numbered heading at all
      # (their header block is closed by a rule of dashes, which the cleaning
      # pass strips before this one runs). Without this their closing signature
      # line renders as a centred bold white court name.
      if intro_mode && !signature_mode && stripped.match?(/\A[[:upper:]\d]/) && stripped.match?(JURISPRUDENCE_BODY_TITLE) &&
         (!party_block || stripped.match?(/\A\d/) || all_lines[line_index + 1]&.strip&.match?(/\A\d+\.\s/))
        emit_section_heading.call(escaped, 'text-base italic text-gray-900 dark:text-white')
        next
      end
      if intro_mode && !signature_mode && (jurisprudence_recital_start?(all_lines, line_index, stripped, case_number) ||
                                           stripped.match?(JURISPRUDENCE_SIGNATURE_OPENER) ||
                                           (party_block && stripped.match?(JURISPRUDENCE_PARTY_END)) ||
                                           jurisprudence_prose_start?(all_lines, line_index, stripped, party_block))
        # Flush BEFORE clearing, as emit_section_heading and the "Het Hof,"
        # branch do: the party block still sitting in current_para must go out
        # with masthead styling and its <br> joins, not be welded onto the
        # recital as one body paragraph.
        flush_para.call
        intro_mode = false
        unsectioned_prose = true
      end

      if council_order && !signature_mode && line_index >= all_lines.length - 40 &&
         stripped.match?(/\A(?:Deze\b|Ainsi\b|De\s+griffier\b|Le\s+greffier\b)/i) &&
         all_lines[line_index, 5].join.match?(JURISPRUDENCE_ORDER_CLOSING)
        flush_para.call
        intro_mode = false
        signature_mode = true
      end

      # section_start lines fall through to the detection below, which is what
      # ends the masthead; without that guard the intro swallows them forever.
      bullet = stripped.match?(/\A[•◦○➢►▪■]\s+\S/) ||
               (stripped.match?(/\A-\s+\S/) && (@in_bullet_list || last_ended_colon))
      in_intro = intro_mode && !section_start.call(stripped, all_lines[line_index + 1].to_s.strip)
      if in_intro
        # A party name can be just as capitalised as a court name, and can
        # wrap over several lines. Keep the introduction's line breaks.
        if (label = stripped[JURISPRUDENCE_PARTY_LABEL])
          flush_para.call
          party_block = true
          html_parts << "<p class=\"font-semibold text-gray-900 dark:text-white mt-3 mb-1\">#{ERB::Util.html_escape(label)}</p>"
          name = stripped.delete_prefix(label).strip
          current_para << ERB::Util.html_escape(name) unless name.empty?
          last_ended_colon = stripped.end_with?(':')
          next
        end

        # A party can list several representatives. Let the usual list
        # renderer handle those lines, including a wrapped list item.
        if party_block && !bullet && !(@in_bullet_list && jurisprudence_continues?(last_li_plain, stripped))
          close_list.call
          current_para << escaped
          last_ended_colon = stripped.end_with?(':')
          next
        end
      end

      # Some opinions have no section title. A confirmed closing roster
      # is still distinct from the court name at the top of the document.
      if in_intro && !party_block && !members&.key?(line_index) && !opinion_prose&.include?(line_index)
        # A bare "A. 123.456/II-12.345" only belongs here after the decision
        # date. Otherwise require a docket label. Keep the line indices for
        # the heading detectors and leave the usual gap after the pair.
        if stripped.match?(/\A(?:n[°ºor]|in\b|en\b|dans\b)/i) &&
           (reference = JURISPRUDENCE_COUNCIL_REFERENCE.match(all_lines[line_index, 5].join))
          flush_para.call
          consumed_through = line_index + reference[0].count("\n")
          html_parts << tag.p(reference[:decision].squish, class: 'text-center text-gray-700 dark:text-gray-300 mb-1') if reference[:decision]
          html_parts << tag.p(reference[:docket].squish, class: 'text-center text-gray-700 dark:text-gray-300 mb-4')
          next
        end

        # Court name / chamber lines: mostly uppercase, >10 chars (allows "VIe", "d'", etc.)
        # Exclude reference numbers with digits/slashes (e.g., "A. 232.515/VI-21.944")
        alpha_chars = stripped.gsub(/[^a-zA-ZÀ-ÖØ-öø-ÿ]/, '')
        upper_ratio = alpha_chars.empty? ? 0 : alpha_chars.gsub(/[^A-ZÀ-ÖØ-Ý]/, '').length.to_f / alpha_chars.length
        if stripped == 'STAATSRAT' || (stripped.length >= 10 && upper_ratio > 0.75 && stripped.match?(/[A-Z]{3,}/) && !stripped.match?(/\d{2,}/))
          flush_para.call
          html_parts << "<p class=\"text-center font-bold text-gray-900 dark:text-white mb-1\">#{escaped}</p>"
          next

        # "ARRÊT" / "ARREST" / "BESCHIKKING" standalone → centered, bold, larger
        elsif stripped.match?(/\A(?:ARRÊT|ARREST|BESCHIKKING|JUGEMENT|VONNIS|URTEIL|BESCHLUSS|ENTSCHEID)\z/i)
          flush_para.call
          html_parts << "<p class=\"text-center font-bold text-lg text-gray-900 dark:text-white mt-4 mb-4\">#{escaped}</p>"
          next

        # Case number line: "n° 249.492 du 14 janvier 2021", "no 249.492..."
        elsif stripped.match?(/\A(?:n[°o]\s+|nr\.?\s+)\d/i)
          flush_para.call
          html_parts << "<p class=\"text-center text-gray-700 dark:text-gray-300 mb-4\">#{escaped}</p>"
          next
        end
      end

      # === SECTION HEADING DETECTION ===

      # Once the signature block has opened ("Ainsi prononce ...", "Aldus
      # uitgesproken ..."), everything left is names, dates and courtroom
      # composition. Nothing there is a section heading, and the initials of a
      # judge are indistinguishable from a Roman numeral: "V. SCHMITZ. M.-L.
      # WILLOT-THOMAS." was being rendered as collapsible section V. This guard
      # has to sit here because signature_mode is set further down, after this
      # chain, so it could never protect the chain itself.
      # Columnar layout - two or more tabs, or four or more spaces in a row -
      # is how a signature row is typeset ("GUERET          LEMAL") in courts
      # that never write "Ainsi prononce", so signature_mode never opens for
      # them. A section title is single-spaced text; the columns are the tell.
      # The gap after a leading numeral is exempt: "I.         OBJET ET
      # CONTEXTE" is a heading whose PDF simply put a wide tab-stop there.
      if signature_mode || stripped.sub(/\A[IVXLC]+\.\s+/, '').match?(/\t{2,}| {4,}/)
        current_para << escaped

      # The rapporteur can be named mid-sentence. Keep the introduction to
      # the name, its office and the rest of the sentence in the same flow.
      elsif opinion_prose&.include?(line_index)
        if intro_mode && !party_block
          intro_mode = false
          unsectioned_prose = true
        end
        current_para << escaped

      # The signature labels can follow the last sentence without a blank.
      # Keep the trailing comma and the signature together, outside the report.
      elsif opinion_prose&.include?(line_index - 1) && !members.key?(line_index) &&
            stripped.match?(/\A(?:DE|LE) \p{Lu}{5,16}(?:\s+[-–—]\s+(?:DE|LE) \p{Lu}{5,16})?,\z/)
        flush_para.call
        current_para << escaped

      # Some older opinions end with members and offices without a closing
      # formula. Keep each entry separate and resume normal heading detection
      # immediately afterwards, including for any appended provisions.
      elsif members&.key?(line_index)
        flush_para.call
        consumed_through = members.fetch(line_index)
        entry = all_lines[line_index..consumed_through].map(&:strip).join(' ')
        if jurisprudence_opinion_entry_continues?(all_lines, line_index, consumed_through)
          # Suppress the false heading, but do not finish the paragraph in
          # the middle of an office, a signature or the sentence after it.
          current_para << ERB::Util.html_escape(entry)
          opinion_prose << (consumed_through + 1)
        else
          html_parts << tag.p(entry, class: 'mb-3')
        end

      # A quoted decision has its own numbering inside the court's facts.
      # It must not close that section or take over the judgment's outline.
      elsif quoted_headings.include?(line_index)
        flush_para.call
        html_parts << "<h4 class=\"text-sm font-semibold text-gray-800 dark:text-gray-200 mt-4 mb-1\">#{escaped}</h4>"

      # Roman numeral sections: "I. Onderwerp van de beroepen", "II. Procédure", "III. Faits"
      elsif stripped.match?(/\A[IVXLC]+\.\s+\S/) && !stripped.match?(JURISPRUDENCE_INITIALS_ONLY)
        emit_section_heading.call(escaped, 'text-base italic text-gray-900 dark:text-white')

      # Major case components (standalone, mixed-case, often italic in PDF):
      # "Het Arbitragehof,", "Het Grondwettelijk Hof,", "wijst na beraad het volgende arrest :"
      elsif stripped.match?(JURISPRUDENCE_COURT_OPENER) || stripped.match?(/\AIn zake\s*:/i)
        flush_para.call
        # "Het Hof," and "wijst na beraad" are the court opening its reasoning:
        # the masthead is over, so the prose that follows is body, not intro.
        # "In zake :" is the opposite - it introduces the parties and belongs to
        # the masthead, whose line breaks must survive.
        intro_mode = false unless stripped.match?(/\AIn zake/i)
        html_parts << "<p class=\"mb-3 italic text-gray-600 dark:text-gray-400\">#{escaped}</p>"

      # Court composition blocks: "samengesteld uit de voorzitters..."
      elsif stripped.match?(/\Asamengesteld uit/i)
        flush_para.call
        html_parts << "<p class=\"mb-3 text-sm italic text-gray-500 dark:text-gray-400\">#{escaped}</p>"

      # "Arrest nr. 107/98" / "Rolnummers 1182, 1183"
      elsif stripped.match?(/\A(?:Arrest\s+nr\.|Rolnummer|Arrêt\s+n°)/i)
        flush_para.call
        html_parts << "<p class=\"mb-2 font-semibold text-gray-800 dark:text-gray-200\">#{escaped}</p>"

      # All-caps section titles > 8 chars: "BESLISSING VAN HET HOF", "CASSATIEMIDDEL", etc.
      elsif stripped.match?(/\A[A-ZÉÈÊÀÂÙÛÔÎÇÖ\s\-'.]{8,}\z/) && stripped.length < 80 && !stripped.match?(JURISPRUDENCE_INITIALS_ONLY) &&
            (intro_mode || current_para.empty? || !jurisprudence_continues?(current_para.last, stripped))
        emit_section_heading.call(escaped, 'text-sm font-bold uppercase tracking-wide text-gray-800 dark:text-gray-200')

      # Sub-section numbering: "V.1. Thèse de la partie requérante", "VI.2. Appréciation"
      elsif stripped.match?(/\A[IVXLC]+\.\d+\.\s+\S/)
        flush_para.call
        intro_mode = false
        html_parts << "<h4 class=\"text-sm font-semibold text-gray-800 dark:text-gray-200 mt-4 mb-1 pl-4\">#{escaped}</h4>"

      # Lettered sub-sections: "A. Standpunt van de...", "B. Beoordeling"
      # Only match short standalone lines (not "M. Christian Amelynck, premier...")
      # Same markup as a quoted decision's heading above, but a separate test: that one must win before the
      # roman-numeral and all-caps branches, this one only after them.
      elsif stripped.match?(/\A[A-Z]\.\s+[A-ZÉÈÊÀ]/) && stripped.length < 60 && !stripped.match?(JURISPRUDENCE_INITIALS_ONLY) # rubocop:disable Lint/DuplicateBranch
        flush_para.call
        html_parts << "<h4 class=\"text-sm font-semibold text-gray-800 dark:text-gray-200 mt-4 mb-1\">#{escaped}</h4>"

      # Numbered decision points: "1. Krachtens de artikelen...", "2. De overheid...", "3.1. Het middel..."
      elsif stripped.match?(/\A\d{1,3}(?:\.\d{1,3})*\.\s+[A-ZÉÈÊÀÂÙÛÔÎÇ“‘«("]/)
        flush_para.call
        num_part = escaped[/\A\d{1,3}(?:\.\d{1,3})*\./]
        rest_part = escaped[num_part.length..].lstrip
        current_para << "<strong class=\"text-gray-900 dark:text-white\">#{num_part}</strong> #{rest_part}"

      # "PAR CES MOTIFS," / "OM DIE REDENEN," / "BESLUIT" - decision header
      elsif dispositif_line.call(stripped)
        # Justification can leave a noun alone on a line. In opinions with
        # no preceding section title the sentence is already body text.
        if current_para.any? && stripped.match?(/\A[[:lower:]]/) && jurisprudence_continues?(current_para.last, stripped)
          intro_mode = false
          current_para << escaped
        else
          emit_section_heading.call(escaped, 'text-base font-bold text-gray-900 dark:text-white uppercase tracking-wide')
        end

      # "LE CONSEIL D'ÉTAT DÉCIDE :" / "HET HOF BESLIST :" - decision sub-header
      elsif stripped.match?(/\A(?:LE CONSEIL D.ÉTAT DÉCIDE|L[EA] COUR|HET HOF BESLIST|DE RAAD)\s*:?\s*\z/i)
        flush_para.call
        html_parts << "<p class=\"font-bold text-center text-gray-900 dark:text-white mt-2 mb-3\">#{escaped}</p>"

      # "Article 1er." / "Article 2." / "Artikel 1." - decision article numbers
      elsif stripped.match?(/\A(?:Article|Artikel)\s+\d+(?:er|ère|e|ste|de)?\s*\.\s*\z/i)
        flush_para.call
        html_parts << "<p class=\"font-semibold text-gray-900 dark:text-white mt-4 mb-1\">#{escaped}</p>"

      # Bullet list items: "• text", "◦ text", "○ text", "➢ text" always; "-" only after colon or in existing list
      elsif bullet
        # The lead-in goes out before the list; an open list stays open for
        # this item (a paragraph still pending inside it closes the list first).
        flush_para.call unless current_para.empty?
        # Strip the bullet character and leading space
        last_li_plain = stripped.sub(/\A[•◦○➢►▪■-]\s+/, '')
        # Open a <ul> if we're not already in one; a list the source writes with dashes keeps them (Sol
        # 08:17:34Z; shared/_reading_styles draws the marker), any other keeps the disc.
        unless @in_bullet_list
          marker = stripped.start_with?('-') ? ' data-list-marker="dash"' : ''
          html_parts << "<ul class=\"mb-3 ml-6 list-disc space-y-1 text-gray-700 dark:text-gray-300\"#{marker}>"
          @in_bullet_list = true
        end
        html_parts << "<li>#{ERB::Util.html_escape(last_li_plain)}</li>"
        last_li_index = html_parts.size - 1

      # A list item whose words the extraction put on lines of their own keeps
      # them ("➢ Uitvoering" / "aan" / "de" / "evaluatiestudie").
      elsif @in_bullet_list && last_li_index && jurisprudence_continues?(last_li_plain, stripped)
        last_li_plain = "#{last_li_plain} #{stripped}"
        html_parts[last_li_index] = "<li>#{ERB::Util.html_escape(last_li_plain)}</li>"

      else
        # Close any open bullet list before regular content
        if @in_bullet_list
          html_parts << '</ul>'
          @in_bullet_list = false
        end
        # Detect signature block: "Ainsi prononcé" / "Aldus uitgesproken" / "Dit arrest is uitgesproken" / ...
        if !signature_mode && stripped.match?(JURISPRUDENCE_SIGNATURE_OPENER)
          flush_para.call
          signature_mode = true
        end
        unless signature_mode || intro_mode
          if subheadings.include?(line_index)
            flush_para.call
            html_parts << "<h4 class=\"text-sm font-semibold text-gray-800 dark:text-gray-200 mt-4 mb-1\">#{escaped}</h4>"
            last_ended_colon = false
            previous_plain = stripped
            next
          end
          # A line longer than two of a PDF's wrapped lines rejoined (240 characters) is a whole paragraph in any text,
          # also below the one-line threshold (Sol 15:16:25Z: an invented text with 2 long lines of 9 welded the next
          # sentence onto one); in a PDF's text this follows only an odd long line, and only there.
          if current_para.any? && previous_plain &&
             jurisprudence_paragraph_break?(previous_plain, stripped, one_line_paragraphs, council_order || unsectioned_prose)
            flush_para.call
          end
        end
        current_para << escaped
      end
      # Track if this line ends with ':' for context-aware dash bullet detection
      last_ended_colon = stripped.end_with?(':')
      previous_plain = stripped
    end

    flush_para.call
    # Close any trailing bullet list
    if @in_bullet_list
      html_parts << '</ul>'
      @in_bullet_list = false
    end
    close_section.call
    html_parts.join("\n").html_safe
  end

  # The case page's blocks as plain text, for the Word, Typst and ODT downloads
  # (owner's repair request of 2026-10-21). The exports used to split the
  # stored text on blank lines themselves, so they kept every fragment the page
  # no longer shows; now they take the page's own paragraphs, headings, list
  # items and signature lines. Each block is [kind, text] with kind :heading
  # (the page's h3), :subheading (its h4), :item or :paragraph; a line break
  # the page keeps (masthead, signature) is "\n" in the text. Text only: the
  # page's inline emphasis is not carried, as the exports never carried it.
  def jurisprudence_export_blocks(text, case_number: nil)
    html = clean_jurisprudence_full_text(text, case_number: case_number).to_s
    Nokogiri::HTML5.fragment(html).css('h3, h4, p, li, blockquote').filter_map do |node|
      kind = { 'h3' => :heading, 'h4' => :subheading, 'li' => :item }.fetch(node.name, :paragraph)
      lines = node.children.map { |child| child.name == 'br' ? "\n" : child.text }.join.split("\n").map(&:squish).reject(&:empty?)
      [kind, lines.join("\n")] unless lines.empty?
    end
  end

  # C0 control characters (tab and newline kept) and DEL.
  CONTROL_CHARACTERS = /[\x00-\x08\x0b-\x1f\x7f]/
  # The party legend of page 2 as the extraction's column clip leaves it:
  # "N-VA" / ":" / name, "ONAFH/INDÉP :" / name, or "N-VA: name" on one line.
  # An entry is confirmed only when its abbreviation is a party of
  # PARTY_LEGEND_NAMES and its text is that party's own name, whole or cut by
  # the clip ("Partij van de Arbeid van België – Parti du Travail de Belgi").
  # In a run of consecutive entries with PARTY_LEGEND_MIN_ENTRIES confirmed
  # entries or more, the confirmed entries go and every other line stays where
  # it is: "Label: text" legal wording, a party with other text than its name
  # ("N-VA: 5 leden"), a glossary or a party named in a sentence is never
  # removed. parl_ocr_pipeline.py's strip_party_legend applies the same rule
  # when a document is extracted.
  PARTY_ABBREVIATION = '[A-Za-zÀ-ÿ&./\\-]+(?: [A-Za-zÀ-ÿ&./\\-]+)?'
  PARTY_LEGEND_ABBREVIATION = /\A#{PARTY_ABBREVIATION}\z/
  PARTY_LEGEND_ABBREVIATION_COLON = /\A#{PARTY_ABBREVIATION}\s*:\z/
  PARTY_LEGEND_ONE_LINE = /\A#{PARTY_ABBREVIATION}\s*:\s*[^:]{2,80}\z/
  PARTY_LEGEND_MIN_ENTRIES = 4
  # A name the clip cut keeps at least this many characters of the party's name.
  PARTY_LEGEND_CLIPPED_NAME_MIN = 12

  # Case, accents, apostrophes, dashes and spacing folded and a closing period
  # dropped, so that the writings of one party name in the legends and in the
  # text layer compare equal.
  def self.party_key(text)
    text = text.unicode_normalize(:nfkd).gsub(/\p{Mn}/, '').tr('’‘', "''")
    text = text.gsub(/[[:space:]]*[‐-―−-][[:space:]]*/, '-')
    text = text.split(/[[:space:]]+/).reject(&:empty?).join(' ').downcase
    text.end_with?('.') ? text[0...-1].rstrip : text
  end

  # The parties of the Chamber's legends since legislature 50, with the name
  # the legend gives each one.
  PARTY_LEGEND_NAMES = [
    ['N-VA', ['Nieuw-Vlaamse Alliantie']],
    ['VB', ['Vlaams Belang', 'Vlaams Blok']],
    ['Vlaams Belang', ['Vlaams Belang']],
    ['MR', ['Mouvement Réformateur']],
    ['PS', ['Parti Socialiste']],
    ['PVDA-PTB', ['Partij van de Arbeid van België – Parti du Travail de Belgique']],
    ['PTB-PVDA', ['Parti du Travail de Belgique – Partij van de Arbeid van België']],
    ['PVDA', ['Partij van de Arbeid van België']],
    ['PTB', ['Parti du Travail de Belgique']],
    ['Les Engagés', ['Les Engagés']],
    ['Vooruit', ['Vooruit']],
    ['cd&v', ['Christen-Democratisch en Vlaams']],
    ['Ecolo-Groen', ['Ecologistes Confédérés pour l’organisation de luttes originales – Groen']],
    ['Ecolo', ['Ecologistes Confédérés pour l’organisation de luttes originales']],
    ['Groen', ['Groen']],
    ['Open Vld', ['Open Vlaamse liberalen en democraten']],
    ['VLD', ['Vlaamse Liberalen en Democraten']],
    ['Anders.', ['Anders.']],
    ['DéFI', ['Démocrate Fédéraliste Indépendant']],
    ['FDF', ['Fédéralistes Démocrates Francophones']],
    ['ONAFH/INDÉP', ['Onafhankelijk-Indépendant']],
    ['INDEP-ONAFH', ['Indépendant-Onafhankelijk']],
    ['ONAFH', ['Onafhankelijk']],
    ['INDÉP', ['Indépendant']],
    ['cdH', ['centre démocrate Humaniste']],
    ['sp.a', ['socialistische partij anders']],
    ['spa', ['socialistische partij anders']],
    ['LDD', ['Lijst Dedecker']],
    ['PP', ['Parti Populaire']],
    ['FN', ['Front National']]
  ].to_h { |abbreviation, names| [party_key(abbreviation), names.map { |name| party_key(name) }.freeze] }.freeze

  # The name of a parliamentary document's type in a language (open-items.md #56: the French RSS feed and French pages
  # showed the stored Dutch "verslag", "wetsontwerp"; Sol, on live 1.1.19, the German list "Verslag"). The corpus stores
  # Dutch keys ("verslag", "tekst_plenaire") and, for some rows, the Dutch or French name ("Projet de loi"); measured on
  # production 2026-11-06, 40 values. The types below are the ones whose meaning is certain; any other stored value is
  # shown as it stands, its underscores as spaces. The names are the Chamber's and the Senate's own where they publish
  # one (the Dutch and French); German and English are descriptive.
  PARLIAMENTARY_TYPE_LABELS = {
    'wetsvoorstel' => { nl: 'Wetsvoorstel', fr: 'Proposition de loi', de: 'Gesetzesvorschlag', en: "Private member's bill" },
    'wetsontwerp' => { nl: 'Wetsontwerp', fr: 'Projet de loi', de: 'Gesetzentwurf', en: 'Government bill' },
    'voorstel van bijzondere wet' => { nl: 'Voorstel van bijzondere wet', fr: 'Proposition de loi spéciale',
                                       de: 'Sondergesetzesvorschlag', en: "Private member's special majority bill" },
    'ontwerp van bijzondere wet' => { nl: 'Ontwerp van bijzondere wet', fr: 'Projet de loi spéciale', de: 'Sondergesetzentwurf',
                                      en: 'Government special majority bill' },
    'amendement' => { nl: 'Amendement', fr: 'Amendement', de: 'Abänderungsantrag', en: 'Amendment' },
    'verslag' => { nl: 'Verslag', fr: 'Rapport', de: 'Bericht', en: 'Report' },
    'aanvullend verslag' => { nl: 'Aanvullend verslag', fr: 'Rapport complémentaire', de: 'Zusätzlicher Bericht',
                              en: 'Supplementary report' },
    'informatieverslag' => { nl: 'Informatieverslag', fr: "Rapport d'information", de: 'Informationsbericht', en: 'Information report' },
    'bijlage' => { nl: 'Bijlage', fr: 'Annexe', de: 'Anlage', en: 'Annex' },
    # The Chamber heads an adopted resolution "TEKST AANGENOMEN IN PLENAIRE VERGADERING RESOLUTIE ..." and "TEXTE ADOPTÉ
    # EN SÉANCE PLÉNIÈRE RÉSOLUTION ..." (DOC 52 1246/006 and 52 1477/010 in both languages, read on production on
    # 2026-11-30); until then the French, German and English sites named it with the stored Dutch "Resolutie". The
    # German and English names are the search filter's, which had them already.
    'resolutie' => { nl: 'Resolutie', fr: 'Résolution', de: 'Resolution', en: 'Resolution' },
    'voorstel van resolutie' => { nl: 'Voorstel van resolutie', fr: 'Proposition de résolution', de: 'Entschließungsvorschlag',
                                  en: 'Motion for a resolution' },
    'voorstel van verklaring' => { nl: 'Voorstel van verklaring', fr: 'Proposition de déclaration', de: 'Erklärungsvorschlag',
                                   en: 'Proposal for a declaration' },
    'voorstel tot herziening' => { nl: 'Voorstel tot herziening', fr: 'Proposition de révision', de: 'Revisionsvorschlag',
                                   en: 'Proposal for revision' },
    'motie' => { nl: 'Motie', fr: 'Motion', de: 'Antrag', en: 'Motion' },
    'advies' => { nl: 'Advies', fr: 'Avis', de: 'Gutachten', en: 'Opinion' },
    'advies van de raad van state' => { nl: 'Advies van de Raad van State', fr: "Avis du Conseil d'État",
                                        de: 'Gutachten des Staatsrates', en: 'Opinion of the Council of State' },
    'erratum' => { nl: 'Erratum', fr: 'Erratum', de: 'Erratum', en: 'Erratum' },
    # 24 stored rows on 2026-11-06; on gesetzguide.be dossier 56-1683 showed it in Dutch (Sol 21:35:15Z).
    'aangenomen tekst' => { nl: 'Aangenomen tekst', fr: 'Texte adopté', de: 'Angenommener Text', en: 'Adopted text' },
    'interpellatie' => { nl: 'Interpellatie', fr: 'Interpellation', de: 'Interpellation', en: 'Interpellation' },
    'mondelinge vraag' => { nl: 'Mondelinge vraag', fr: 'Question orale', de: 'Mündliche Frage', en: 'Oral question' },
    'schriftelijke vraag' => { nl: 'Schriftelijke vraag', fr: 'Question écrite', de: 'Schriftliche Frage', en: 'Written question' },
    # The Chamber's document type 50, "TABELLEN OF LIJSTEN" / "TABLEAUX OU LISTES" (its fiche of dossier 56K0019 in
    # both languages, read 2026-11-13); 439 stored rows that day, shown in Dutch on every site until then.
    'tabellen of lijsten' => { nl: 'Tabellen of lijsten', fr: 'Tableaux ou listes', de: 'Tabellen oder Listen', en: 'Tables or lists' },
    # The Chamber's document type 21, "VOORSTEL REGLEMENT", a proposal to amend the Rules of the Chamber (the fiches of
    # 52K1865, 54K2806, 55K1100, 55K2145 and 55K2353, read 2026-11-30). The Dutch and French names are the ones Sol
    # proposed (2026-11-30 02:23:40Z); the German and English ones are descriptive.
    'voorstel reglement' => { nl: 'Voorstel tot wijziging van het Kamerreglement', fr: 'Proposition de modification du Règlement de la Chambre',
                              de: 'Vorschlag zur Änderung der Geschäftsordnung der Kammer', en: 'Proposal to amend the Rules of the Chamber' }
  }.freeze

  # Every stored form of a type: its key, its Dutch and French names, and the stored variant "voorstel_bijzondere_wet".
  PARLIAMENTARY_TYPE_KEYS = PARLIAMENTARY_TYPE_LABELS.each_with_object({}) do |(key, labels), keys|
    [key, labels[:nl], labels[:fr]].each { |name| keys[name.downcase] = key }
  end.merge('voorstel bijzondere wet' => 'voorstel van bijzondere wet').freeze

  # The document types a search can filter on, with their labels in each language (nil: the document label of
  # parliamentary_type_label). The combined /laws form and the dedicated parliamentary search offer the same list
  # (Sol 2026-11-28 22:40:25Z).
  PARLIAMENTARY_TYPE_OPTIONS = {
    'wetsontwerp' => { nl: 'Wetsontwerp', fr: 'Projet de loi', de: 'Gesetzesentwurf', en: 'Bill' },
    'wetsvoorstel' => { nl: 'Wetsvoorstel', fr: 'Proposition de loi', de: 'Gesetzesvorschlag', en: 'Legislative proposal' },
    'amendement' => { nl: 'Amendement', fr: 'Amendement', de: 'Änderungsantrag', en: 'Amendment' },
    'verslag' => { nl: 'Verslag', fr: 'Rapport', de: 'Bericht', en: 'Report' },
    'aangenomen tekst' => nil,
    'resolutie' => nil,
    'voorstel van resolutie' => nil,
    'voorstel van verklaring' => nil,
    'voorstel reglement' => nil,
    'motie' => { nl: 'Motie', fr: 'Motion', de: 'Antrag', en: 'Motion' },
    'advies' => { nl: 'Advies', fr: 'Avis', de: 'Gutachten', en: 'Advisory' },
    'bijlage' => { nl: 'Bijlage', fr: 'Annexe', de: 'Anhang', en: 'Annex' }
  }.freeze

  # A document's page as a result list, a dossier's navigation or a bookmark names it: that document, in its own language.
  # A bare link opens the site's language version instead (ParliamentaryController#show).
  def parliamentary_document_path(id)
    parliamentary_path(id, same_language: 1)
  end

  # A document's own reference, as the Chamber writes it ("DOC 50 1499/002"), or its number with its dossier's.
  def parliamentary_reference(doc)
    dossier = doc[:dossier_number].to_s.strip
    number = doc[:document_number].to_s.strip
    legislature = doc[:legislature].to_s
    if doc[:parliament] == 'chamber' && legislature.match?(/\A\d{2}\z/) && dossier.match?(/\A\d{1,4}\z/) && number.match?(/\A\d{1,3}\z/)
      "DOC #{legislature} #{dossier.rjust(4, '0')}/#{number.rjust(3, '0')}"
    elsif number == dossier || number.include?('/')
      number
    else
      [dossier, number].compact_blank.join('/')
    end
  end

  # The record as its page heading names it (1.1.142, shared since 1.1.143 by the record page and the full chat): the
  # type the document reads as, from a cut title's cover first (parliamentary_title_parts, 1.1.137), labelled in the
  # document's own language, and the title, continued from the cover when the import cut it; the type only once.
  def parliamentary_record_heading(document)
    stored = ParliamentaryHelper.document_title(document)
    cleaned_title = clean_parliamentary_title_display(stored, document[:dossier_number])
    display_type = parliamentary_document_type(document).presence
    if ParliamentaryHelper.legacy_cut_title?(stored)
      cover_type, cover_subject = parliamentary_title_parts(document.merge(cover: document[:content].to_s[0, 4000]))
      cleaned_title = cover_subject if cover_subject.present?
      display_type = cover_type.presence || display_type
    end
    language = document[:language].presence || ParliamentaryRelations.document_language
    type_prefix = display_type ? parliamentary_type_label(display_type, language) : nil
    full_title = type_prefix && !parliamentary_title_names_type?(cleaned_title, type_prefix) ? "#{type_prefix} #{cleaned_title}" : cleaned_title
    { cleaned_title: cleaned_title, display_type: display_type, type_prefix: type_prefix, full_title: full_title }
  end

  # The record's institution in the reader's language, or nil for a record without one: the bare key
  # "public_navigation.parliaments." names the whole list (Sol 2026-12-02 08:27:53Z).
  def parliamentary_institution_label(document)
    return nil if document[:parliament].blank?

    t("public_navigation.parliaments.#{document[:parliament]}", default: document[:parliament].to_s.capitalize)
  end

  # The chatbot's name for the record (Sol 2026-12-02 08:09:58Z and 08:27:53Z): institution · the record's own official
  # reference, or the row number where it has none · its type and full title in its own language, the type alone where
  # the record has no title of its own (not the heading's "Dossier 7-349" placeholder).
  def parliamentary_record_identity(document, heading = parliamentary_record_heading(document))
    reference = parliamentary_reference(document).presence ||
                "#{I18n.locale == :de ? 'Dokument' : 'Document'} #{document[:id]}"
    own_title = !ParliamentaryHelper.generic_parl_title?(ParliamentaryHelper.document_title(document))
    title = (html_to_plain_text(heading[:full_title]).strip.presence if own_title) || heading[:type_prefix]
    [parliamentary_institution_label(document), reference, title].compact_blank.join(' · ')
  end

  # A saved row must still identify the individual document outside its search results. type_key names another type
  # than the one the document reads as, former_label names the type as before 1.1.128, and stored_title takes the
  # stored title where DOCUMENT_TITLE_CORRECTIONS gives the document's own: the bookmarks recognise a label generated
  # before a rule changed that type, a type was given its names (NAMED_SINCE_1_1_128) or a title was corrected.
  def parliamentary_bookmark_title(doc, type_key: nil, former_label: false, stored_title: false)
    reference = parliamentary_reference(doc)
    type_key, subject = parliamentary_title_parts(doc, type_key: type_key, stored_title: stored_title)
    language = doc[:language].presence || ParliamentaryRelations.document_language
    type = former_label ? former_parliamentary_type_label(type_key, language) : parliamentary_type_label(type_key, language)
    title = parliamentary_title_names_type?(subject, type) ? subject : [type, subject].compact_blank.join(' ')
    label = [reference, title].compact_blank.join(' · ').presence || "Document #{doc[:id]}"
    label.truncate(500, separator: /\s/, omission: '…')
  end

  # A document's type and subject, as its bookmarks, its page and its chatbot card show them (1.1.137: the card of
  # 41347's French report ended "réglant l'install", Sol 2026-12-01 16:38:05Z and 16:52:52Z). Where the import cut the
  # stored title at LEGACY_TITLE_CUT characters, the subject continues from the document's cover (doc[:cover], the first
  # 4,000 characters of its text) when the cover carries it whole, with the type the cover gives; otherwise it ends at
  # its last whole word with an ellipsis, so it never reads as complete. Any other title is the cleaned stored one.
  def parliamentary_title_parts(doc, type_key: nil, stored_title: false)
    dossier = doc[:dossier_number].to_s.strip
    number = doc[:document_number].to_s.strip
    raw = (stored_title ? doc[:title] : ParliamentaryHelper.document_title(doc)).to_s
    subject = clean_parliamentary_title_display(raw).squish unless [dossier, number].include?(raw.strip)
    type_key ||= parliamentary_document_type(doc)
    if subject.present? && ParliamentaryHelper.legacy_cut_title?(raw)
      cover_title = parliamentary_cover_title(doc, subject.delete_suffix('…'))
      if cover_title
        paper_type, subject = cover_title
        type_key = paper_type || type_key
      elsif !raw.match?(/\s\z/)
        # The import kept only 200 characters; the final token may be part of a word.
        subject = subject.sub(/\S+…\z/, '').rstrip
        subject += '…' if subject.present?
      end
    end
    [type_key, subject]
  end

  # The heading of a document whose stored title the import cut: its type in the document's own language before its
  # subject, unless the subject already opens with it, as its page heads it. The chatbot card shows it, so that the
  # French report 41347 reads "Rapport modifiant ..." and not "modifiant ..." (Sol 2026-12-01 17:36:15Z).
  def parliamentary_recovered_heading(doc)
    type_key, subject = parliamentary_title_parts(doc)
    return subject if subject.blank?

    type = parliamentary_type_label(type_key, doc[:language].presence || ParliamentaryRelations.document_language)
    parliamentary_title_names_type?(subject, type) ? subject : [type, subject].compact_blank.join(' ')
  end

  # In these Chamber covers the subject is a block of text ending at a stand-alone bill heading.
  # Accept it only if it continues the entire stored fragment. A reference in "Voir aussi" cannot identify this paper.
  COVER_HEADINGS = {
    'fr' => { bills: { 'PROJET DE LOI' => 'wetsontwerp', 'PROPOSITION DE LOI' => 'wetsvoorstel' },
              report: 'RAPPORT', contents: 'SOMMAIRE', adoption: 'TEXTE ADOPTÉ', commission: 'PAR LA COMMISSION' },
    'nl' => { bills: { 'WETSONTWERP' => 'wetsontwerp', 'WETSVOORSTEL' => 'wetsvoorstel' },
              report: 'VERSLAG', contents: 'INHOUD', adoption: 'TEKST AANGENOMEN', commission: 'DOOR DE COMMISSIE' }
  }.freeze

  def parliamentary_cover_title(doc, fragment)
    headings = COVER_HEADINGS[doc[:language]]
    return unless headings && doc[:cover].present?

    # PDF text extraction sometimes puts a space after a ligature within a word ("modiﬁ ant").
    lines = doc[:cover].gsub(/(\p{Ll}[ﬀ-ﬆ]) (?=\p{Ll})/, '\1').unicode_normalize(:nfkc).lines.map(&:squish)
    prefix = fragment.tr('’', "'")
    start = lines.index do |line|
      opening = line.tr('’', "'")
      opening.length >= 12 && (prefix.start_with?(opening) || opening.start_with?(prefix))
    end
    return unless start

    ending = lines.index.with_index { |line, i| i > start && (line.empty? || line == line.upcase) }
    return unless ending && headings[:bills].key?(lines[ending])

    subject = lines[start...ending].join(' ').sub(/\s+\((?:déposée? par|ingediend door)\b.*\)\z/i, '')
    return unless subject.tr('’', "'").start_with?(prefix)

    header = lines.take(start)
    heading = header.take_while { |line| !line.match?(/\A(?:Voir(?: aussi)?|Documents|Zie(?: ook)?|Stukken)\s*:/i) }
    # A cover can place its references first. The report's own contents heading, or the
    # commission attribution attached to the subject, identifies the paper independently.
    report, contents, adoption, commission = headings.values_at(:report, :contents, :adoption, :commission)
    attribution = header.reverse.take_while { |line| line.match?(/\p{Lu}/) && line == line.upcase }
    papers = []
    papers << 'verslag' if heading.include?(report) || header.each_cons(2).include?([report, contents])
    papers << 'aangenomen tekst' if heading.include?(adoption) || (header.last == adoption && attribution.include?(commission))
    type = papers.first if papers.one?
    type ||= headings[:bills][lines[ending]] if doc[:document_number].to_s == '001' && papers.empty?
    [type, subject]
  end

  def parliamentary_type_options(locale = I18n.locale)
    locale = locale.to_s.to_sym
    PARLIAMENTARY_TYPE_OPTIONS.map do |key, labels|
      [labels ? labels.fetch(locale, labels[:nl]) : parliamentary_type_label(key, locale), key]
    end
  end

  def parliamentary_type_label(type, locale = I18n.locale)
    shown = type.to_s.tr('_', ' ').squish
    return nil if shown.empty?

    labels = PARLIAMENTARY_TYPE_LABELS[PARLIAMENTARY_TYPE_KEYS[shown.downcase]]
    labels ? labels.fetch(locale.to_s.to_sym, labels[:nl]) : shown.upcase_first
  end

  # The types PARLIAMENTARY_TYPE_LABELS lists since 1.1.128, and how a label generated before then named them: a
  # "resolutie" as stored, in every language; a proposal to amend the Rules not at all, its documents having no type
  # (Sol 2026-11-30 02:23:54Z: the French record of 55K2145001).
  NAMED_SINCE_1_1_128 = { 'resolutie' => :as_stored, 'voorstel reglement' => :typeless }.freeze

  # A type's name as a label generated before 1.1.128 gave it, so that label is still recognised.
  def former_parliamentary_type_label(type, locale = I18n.locale)
    shown = type.to_s.tr('_', ' ').squish
    case NAMED_SINCE_1_1_128[PARLIAMENTARY_TYPE_KEYS[shown.downcase]]
    when :as_stored then shown.upcase_first
    when :typeless then nil
    else parliamentary_type_label(type, locale)
    end
  end

  # Whether a title already opens with its type's name, so the page's heading puts no label before it: as the label
  # reads, or with the name's first word one letter off, as the Chamber's own fiche titles 56K1920001 "Voorsel van
  # resolutie inzake ..." (sic; Sol 2026-11-29 06:45:15Z), so the heading does not read "Voorstel van resolutie Voorsel
  # van resolutie". The rest of a name of several words must read as the label does; a name of one word is never
  # taken for a misspelling.
  def parliamentary_title_names_type?(title, label)
    title = title.to_s.downcase
    name = label.to_s.downcase
    return true if name.present? && title.start_with?(name)
    # A proposal to amend the Rules is titled in its own words ("Voorstel tot wijziging van artikel 75 van het Reglement
    # ...", "PROPOSITION modifiant le Règlement ..."), never with the type's name: "Voorstel tot wijziging van het
    # Kamerreglement" before it would name the proposal twice.
    return true if PARLIAMENTARY_TYPE_KEYS[name] == 'voorstel reglement' && title.match?(TITLE_PROPOSAL)

    first, rest = name.split(' ', 2)
    opening, after = title.split(' ', 2)
    rest.present? && after.to_s.start_with?(rest) && parliamentary_one_letter_apart?(opening.to_s, first.to_s)
  end

  # The language of a list row's title (Sol 2026-11-29 09:01:23Z): the document's own, as its row holds it, unless the
  # title replaces a placeholder. Then it is the language of the heading it was read from (extracted_title_and_language),
  # or, made up of the type and the dossier, the list's language (clean_parliamentary_title_display).
  def parliamentary_title_language(doc, row_language)
    title = ParliamentaryHelper.repair_windows1252_controls(doc[:title].to_s).strip
    return row_language unless ParliamentaryHelper.generic_parl_title?(title)

    extracted_title_and_language(doc)&.last || ParliamentaryRelations.document_language
  end

  # One letter added, dropped or replaced.
  def parliamentary_one_letter_apart?(word, other)
    return false if word == other || (word.length - other.length).abs > 1

    same = 0
    same += 1 while same < word.length && same < other.length && word[same] == other[same]
    word[(same + (word.length >= other.length ? 1 : 0))..] == other[(same + (other.length >= word.length ? 1 : 0))..]
  end

  # The type a parliamentary document reads as (owner's repair request of
  # 2026-10-21). Every Chamber document 001 of legislature 56 was stored
  # "wetsontwerp" by default, so a private member's bill read "Wetsontwerp
  # Wetsvoorstel tot ..." with a "Wetsontwerp" badge. Document 001 is the
  # dossier's own document and its title (from the fiche) names the type; any
  # other document carries the dossier's title too and keeps its own type.
  #
  # The same default also covers the other proposals a dossier can open with (owner's request of 2026-11-13, via Sol
  # 05:20:06Z): document 85755, "Voorstel van resolutie betreffende ... Beliris", read "Wetsontwerp Voorstel van
  # resolutie ...". Measured on production that day, document 001 stored "wetsontwerp" under 419 resolution titles, and
  # under titles opening "Voorstel tot herziening", "Voorstel van bijzondere wet" and "Projet de loi spéciale". Only the
  # opening words of the title count, never a word inside it; a special law comes before the plain law it begins
  # with. A title that opens as a proposal of a kind not listed here ("Voorstel tot wijziging van het Reglement") is
  # not a bill either, so it gets no type rather than a wrong one. The stored type and title are unchanged.
  # A revision is the Constitution's only when the title names it (Sol 09:56:03Z, on the 1.1.46 seal): "Voorstel tot
  # herziening van het Reglement van de Kamer" opens the same way. On production on 2026-11-13, 3 of the document 001
  # revision titles stored as a bill named no Constitution (two decrees, the Chamber's rules); they get no type.
  # A revision of something with "het"/"du"/"des" ("van het Reglement", "du Règlement") is not the Constitution's,
  # even when the title goes on to cite it (Sol 14:08:19Z); a Constitution revision reads "van de Grondwet", "van
  # artikel ...", "van titel ...", "de la Constitution", "de l'article ...". Measured on the 42 document 001
  # revision titles stored as a bill on production on 2026-11-13: the same result as without this exclusion. The
  # spaces before the exclusion are taken whole (possessive), so a repeated space ("herziening  van het"), which the
  # title cleaner keeps, cannot give one back and let the exclusion look past it (Sol 16:17:11Z).
  TITLE_DOCUMENT_TYPES = [
    ['voorstel van bijzondere wet', /\A(?:voorstel\s+van\s+bijzondere\s+wet|proposition\s+de\s+loi\s+sp[ée]ciale)\b/i],
    ['ontwerp van bijzondere wet', /\A(?:ontwerp\s+van\s+bijzondere\s+wet|projet\s+de\s+loi\s+sp[ée]ciale)\b/i],
    ['voorstel van resolutie', /\A(?:voorstel\s+van\s+resolutie|proposition\s+de\s+r[ée]solution)\b/i],
    ['voorstel tot herziening',
     /\A(?:voorstel\s+tot\s+herziening\s++(?!van\s+het\b).*\bgrondwet\b|
          proposition\s+de\s+r[ée]vision\s++(?!du\b|des\b).*\bconstitution\b)/imx],
    ['voorstel van verklaring', /\A(?:voorstel\s+van\s+verklaring|proposition\s+de\s+d[ée]claration)\b/i],
    ['wetsvoorstel', /\A(?:wetsvoorstel|proposition\s+de\s+loi)\b/i],
    ['wetsontwerp', /\A(?:wetsontwerp|projet\s+de\s+loi)\b/i]
  ].freeze
  # A title that opens as a proposal: not a government bill, whatever type was stored by default.
  TITLE_PROPOSAL = /\A(?:voorstel|proposition)\b/i
  # The stored types a document 001's own title is read past. Besides the bills, "resolutie" (Sol 2026-11-29
  # 06:45:15Z): documents 112801 and 112811, "Voorstel van resolutie betreffende ...", read "Resolutie" on their pages
  # and were found under Resolutie, never under Voorstel van resolutie. On production that day the Chamber's fiches
  # of both dossiers (56K1906, 56K1919) gave the main document "06 VOORSTEL VAN RESOLUTIE", and "resolutie" was no
  # reliable type of a document 001 either: of the 702 document 001 rows stored so, the 16 whose text named no
  # proposal for a resolution were 5 bills, 4 proposals to amend the Rules, 2 declarations of revision and 5 reports.
  # A title that names no type keeps the stored "resolutie", as a bill's keeps its type, unless the document's own
  # heading is a proposal (OWN_TYPE_HEADING).
  TITLE_RETYPED_TYPES = %w[wetsontwerp wetsvoorstel resolutie].freeze

  # A Chamber document 001 stored "resolutie" whose title names no type reads as a proposal for a resolution when its
  # own heading is one (Sol 2026-11-29 08:13:17Z and 18:22:31Z). On production that day 656 of the 702 such rows read
  # "Resolutie" although their first 400 characters named a proposal for a resolution, and the Chamber's fiches of 26
  # of their dossiers (52K0059, 53K1166 and 24 drawn at random, six per legislature 52 to 55) all give the main
  # document "Document type 06 VOORSTEL VAN RESOLUTIE", whatever the dossier's status. The heading is the first type
  # heading in capitals of the opening, in Dutch or French: a predecessor or citation list ("Voir: ... 001: Proposition
  # de résolution de ...") is written in sentence case, and a report or adopted text that cites the proposal opens
  # with its own heading first. Read so, 650 rows read as proposals. Four reports or report contents that cite one,
  # two proposals whose opening is their summary (55K1954001) and the 19 rows whose opening names none kept
  # "resolutie"; since 1.1.128 each has its fiche's type by number (DOCUMENT_TYPE_CORRECTIONS).
  OWN_HEADING_WINDOW = 400
  OWN_TYPE_HEADING = /(?<![[:alpha:]])(VOORSTEL\s+VAN\s+RESOLUTIE|PROPOSITION\s+DE\s+R[ÉE]SOLUTION|VOORSTEL\s+VAN\s+VERKLARING|
                      PROPOSITION\s+DE\s+D[ÉE]CLARATION|WETSVOORSTEL|PROPOSITION\s+DE\s+LOI|WETSONTWERP|PROJET\s+DE\s+LOI|
                      AANGENOMEN\s+TEKST|TEXTE\s+ADOPT[ÉE]|RESOLUTIE|R[ÉE]SOLUTION|VERSLAG|RAPPORT|AMENDEMENTS?|ADVIES|AVIS|
                      VOORSTEL\s+TOT|PROPOSITION\s+DE\s+MODIFICATION|MOTIE|MOTION)(?![[:alpha:]])/x
  OWN_PROPOSAL_HEADING = /\A(?:VOORSTEL\s+VAN\s+RESOLUTIE|PROPOSITION\s+DE\s+R[ÉE]SOLUTION)\z/
  # The opening as the queries read it, for the rows the rule can apply to only. Reading the first 400 characters of
  # the text cost ten times the row itself on production (500 random documents 001 on 2026-11-29: 0.149 s and
  # 0.128 s for the title, 1.562 s for the title and the opening; their texts' median length 12,873 characters).
  OWN_HEADING_SQL = "CASE WHEN document_number = '001' AND document_type = 'resolutie' AND parliament = 'chamber' " \
                    "THEN substr(content, 1, #{OWN_HEADING_WINDOW}) END".freeze

  # The first characters of a document's stored text, as each path holds it: :opening where a query reads only those
  # (the type map, the dossier timeline, the /laws rows, the bookmarks), the whole :content on the document's page,
  # the raw :description of the dedicated list's rows.
  def self.document_opening(document)
    (document[:opening] || document[:content] || document[:description]).to_s[0, OWN_HEADING_WINDOW]
  end

  def self.own_proposal_heading?(opening)
    heading = own_headings(opening.to_s[0, OWN_HEADING_WINDOW], OWN_TYPE_HEADING).first&.[](1)
    heading.present? && heading.match?(OWN_PROPOSAL_HEADING)
  end

  # A type heading right after a document number and a colon is an item of a predecessor or citation list, also when
  # it is written in capitals ("Zie: Doc 56 1234/001: VOORSTEL VAN RESOLUTIE. VERSLAG ..."; Sol 2026-11-29 21:38:27Z),
  # not the document's own heading. A cover's reference to the document itself ("DOC 53 1166/001") has no colon.
  LIST_ITEM_BEFORE = /\d{3}\s*:\s*\z/

  # The matches of pattern in text that are not list items, in order.
  def self.own_headings(text, pattern)
    text.to_s.to_enum(:scan, pattern).map { Regexp.last_match }.reject do |match|
      text[0, match.begin(0)].match?(LIST_ITEM_BEFORE)
    end
  end

  # Documents whose type the Chamber's own fiche gives and the stored default contradicts, one by one, where no
  # general rule is reliable (owner's request via Sol, 2026-11-13 14:24:06Z). The dossier table's type is not one:
  # on production that day it disagreed with the type a document 001 title names in dozens of dossiers (64 bill
  # titles under "WETSVOORSTEL", 13 private member's bills under "VOORSTEL VAN RESOLUTIE"). Keyed by parliament,
  # legislature, dossier and document number, never by row id. The stored type is unchanged.
  # - 56K0019001 (document 53683), "Orde van voorrang der regeringsleden.", stored "wetsontwerp": the fiche of
  #   dossier 56K0019 gives main document 56K0019001 "Document type 50 TABELLEN OF LIJSTEN" (read 2026-11-13, in
  #   Dutch and French), as its documents 002 to 006 are stored.
  # - 56K0613001 and 56K0614001 (documents 54902, 54903), revisions of the 1830 decrees nr. 3 and nr. 5, stored
  #   "wetsontwerp": the fiches of dossiers 56K0613 and 56K0614 give each main document "Document type 08 VOORSTEL TOT
  #   HERZIENING" (read 2026-11-13; Sol 2026-11-14 04:47:11Z). Their titles do not name the Constitution, so the title
  #   rule gives them no type; the label "Voorstel tot herziening" does not say whose revision, and is true of them.
  #   54K2806001 is the Chamber's type 21, "VOORSTEL REGLEMENT" (below).
  # - 56K1920001 (document 112812), stored "resolutie": the fiche of dossier 56K1920 titles it "Voorsel van resolutie
  #   inzake de ontwikkeling van een laserstrategie ..." (sic) and gives main document 56K1920001 "Document type 06
  #   VOORSTEL VAN RESOLUTIE" (read 2026-11-29, Sol 06:45:15Z); its own text reads "VOORSTEL VAN RESOLUTIE". The
  #   misspelt title opens with no type's name, so the title rule cannot read it.
  # - 54K2745001 (documents 38912 and 31594), stored "verslag" and without a type: the fiche of dossier 54K2745 gives
  #   main document 54K2745001 "Document type 07 VOORSTEL VAN VERKLARING" (read 2026-11-29). The French title opens
  #   "PROPOSITON DE DÉCLARATION" (sic), which the title rule cannot read, and a stored "verslag" is not read past.
  # - 55K1322001 (document 41346), stored "motie": the fiche of dossier 55K1322 gives main document 55K1322001
  #   "Document type 05 WETSVOORSTEL" (read 2026-11-29; Sol 11:51:15Z: its own heading is PROPOSITION DE LOI).
  # - The 25 catalogue records of Chamber documents 001 stored "resolutie" that still read so after 1.1.127 (of 702
  #   such records on production on 2026-11-30): 19 whose first 400 characters name no proposal for a resolution, 4
  #   reports that cite one, and 55K1954001 in both languages, which opens with its summary. The fiches of their 23
  #   dossiers (read 2026-11-30) give each main document's type: "05 WETSVOORSTEL" 52K1929, 52K2059, 54K1269, 54K2533,
  #   55K0631, 55K1011; "23 VERSLAG" 53K1863 (filed with the Senate's 53S1295001), 54K2096, 55K0395, 55K0801, 55K1767,
  #   55K2069, 55K2189, 55K2503, 55K2579, 55K2907; "07 VOORSTEL VAN VERKLARING" 55K0932; "06 VOORSTEL VAN RESOLUTIE"
  #   55K1848, 55K1954, 55K2200; "21 VOORSTEL REGLEMENT" 52K1865, 55K2145, 55K2353.
  # - The Chamber's type 21, "VOORSTEL REGLEMENT", a type with names of its own since 1.1.128 (Sol 2026-11-30
  #   02:23:40Z and 03:08:31Z): besides those three, 54K2806001 and 55K1100001, and 54K0889001, 54K1338001, 54K1550001
  #   and 55K1085001, whose French or Dutch record has no stored type (their fiches read 2026-11-30). Their other
  #   records were stored "wetsontwerp", "resolutie", "verslag", "motie", "wetsvoorstel" or "amendement". A proposal to
  #   amend the Rules whose fiche has not been read keeps no type.
  DOCUMENT_TYPE_CORRECTIONS = {
    ['chamber', 52, 1865, '001'] => 'voorstel reglement',
    ['chamber', 52, 1929, '001'] => 'wetsvoorstel',
    ['chamber', 52, 2059, '001'] => 'wetsvoorstel',
    ['chamber', 53, 1863, '001'] => 'verslag',
    ['chamber', 54, 889, '001'] => 'voorstel reglement',
    ['chamber', 54, 1269, '001'] => 'wetsvoorstel',
    ['chamber', 54, 1338, '001'] => 'voorstel reglement',
    ['chamber', 54, 1550, '001'] => 'voorstel reglement',
    ['chamber', 54, 2096, '001'] => 'verslag',
    ['chamber', 54, 2533, '001'] => 'wetsvoorstel',
    ['chamber', 54, 2745, '001'] => 'voorstel van verklaring',
    ['chamber', 54, 2806, '001'] => 'voorstel reglement',
    ['chamber', 55, 395, '001'] => 'verslag',
    ['chamber', 55, 631, '001'] => 'wetsvoorstel',
    ['chamber', 55, 801, '001'] => 'verslag',
    ['chamber', 55, 932, '001'] => 'voorstel van verklaring',
    ['chamber', 55, 1011, '001'] => 'wetsvoorstel',
    ['chamber', 55, 1085, '001'] => 'voorstel reglement',
    ['chamber', 55, 1100, '001'] => 'voorstel reglement',
    ['chamber', 55, 1322, '001'] => 'wetsvoorstel',
    ['chamber', 55, 1767, '001'] => 'verslag',
    ['chamber', 55, 1848, '001'] => 'voorstel van resolutie',
    ['chamber', 55, 1954, '001'] => 'voorstel van resolutie',
    ['chamber', 55, 2069, '001'] => 'verslag',
    ['chamber', 55, 2145, '001'] => 'voorstel reglement',
    ['chamber', 55, 2189, '001'] => 'verslag',
    ['chamber', 55, 2200, '001'] => 'voorstel van resolutie',
    ['chamber', 55, 2353, '001'] => 'voorstel reglement',
    ['chamber', 55, 2503, '001'] => 'verslag',
    ['chamber', 55, 2579, '001'] => 'verslag',
    ['chamber', 55, 2907, '001'] => 'verslag',
    ['chamber', 56, 19, '001'] => 'tabellen of lijsten',
    ['chamber', 56, 613, '001'] => 'voorstel tot herziening',
    ['chamber', 56, 614, '001'] => 'voorstel tot herziening',
    ['chamber', 56, 1920, '001'] => 'voorstel van resolutie'
  }.freeze

  def self.document_type_correction(document)
    key = [document[:parliament].to_s, document[:legislature].to_i, document[:dossier_number].to_s.to_i,
           document[:document_number].to_s]
    DOCUMENT_TYPE_CORRECTIONS[key]
  end

  # The title of a record whose stored title is not its document's own, from the Chamber's fiche of its dossier in the
  # record's language (a fiche is titled by its main document, 001): the nine proposals to amend the Rules typed by
  # number above, whose stored titles were taken from their text ("DAMES EN HEREN, ...", the explanatory text, a damaged
  # date before "PROPOSITION"; Sol 2026-11-30 03:08:31Z) or lost words in the extraction ("du Règlement de la concerne
  # ..."). The fiches in Dutch and French were read 2026-11-30. Keyed by parliament, legislature, dossier, document
  # number and language. The stored title is unchanged: the type rules read it, and a label generated from it is still
  # recognised (Api::BookmarksController#generated_parliamentary_title?).
  DOCUMENT_TITLE_CORRECTIONS = {
    ['chamber', 52, 1865, '001', 'nl'] => 'Voorstel tot wijziging van artikel 75 van het Reglement, van de Kamer van volksvertegenwoordigers, wat betreft het aantal leden die een voorstel mogen ondertekenen.',
    ['chamber', 52, 1865, '001', 'fr'] => "Proposition de modification de l'article 75 du Règlement de la Chambre des représentants en ce qui concerne le nombre de membres autorisés à signer une proposition.",
    ['chamber', 54, 889, '001', 'nl'] => 'Voorstel tot wijziging van het Reglement van de Kamer van volksvertegenwoordigers wat betreft de orde in de Kamer en op de tribunes.',
    ['chamber', 54, 889, '001', 'fr'] => "Proposition de modification du Règlement de la Chambre des représentants en ce qui concerne l'ordre à la Chambre et dans les tribunes.",
    ['chamber', 54, 1338, '001', 'nl'] => 'Voorstel tot wijziging van het Reglement van de Kamer van volksvertegenwoordigers wat het vergelijkend examen voor de functies bij de diensten betreft.',
    ['chamber', 54, 1338, '001', 'fr'] => "Proposition de modification du Règlement de la Chambre des représentants en ce qui concerne l'organisation d'un concours pour les fonctions à pourvoir au sein des services.",
    ['chamber', 54, 1550, '001', 'nl'] => 'Voorstel tot wijziging van het Reglement van de Kamer van volksvertegenwoordigers, teneinde te waarborgen dat een daadwerkelijke controle wordt ingesteld op de wapenverkoop door de politiediensten.',
    ['chamber', 54, 1550, '001', 'fr'] => "Proposition modifiant le Règlement de la Chambre des représentants visant à garantir le contrôle effectif des ventes d'armements par la police.",
    ['chamber', 54, 2806, '001', 'nl'] => 'Voorstel tot herziening van het Reglement van de Kamer wat de elektronische stemming betreft.',
    ['chamber', 54, 2806, '001', 'fr'] => 'Proposition de modification du Règlement de la Chambre en ce qui concerne le vote électronique.',
    ['chamber', 55, 1085, '001', 'nl'] => 'Voorstel tot wijziging van artikel 40 van het Reglement van de Kamer van volksvertegenwoordigers, met het oog op de beperking van het parlementair zomerreces tot vier weken.',
    ['chamber', 55, 1085, '001', 'fr'] => "Proposition de modification de l'article 40 du Règlement de la Chambre des représentants en vue de limiter les vacances parlementaires à quatre semaines.",
    ['chamber', 55, 1100, '001', 'nl'] => 'Voorstel tot wijziging van het Reglement van de Kamer van volksvertegenwoordigers teneinde de wijze waarop de Kamer beraadslaagt en besluit aan te passen ten gevolge van een ernstige en uitzonderlijke toestand die de volksgezondheid bedreigt en die het Kamerleden verhindert om fysiek aanwezig te zijn.',
    ['chamber', 55, 1100, '001', 'fr'] => "Proposition modifiant le Règlement de la Chambre des représentants en vue d'adapter la manière dont la Chambre délibère à la suite d'une situation grave et exceptionnelle qui menace la santé publique et qui empêche des membres de la Chambre d'être physiquement présents.",
    ['chamber', 55, 2145, '001', 'nl'] => 'Voorstel tot wijziging van het Reglement van de Kamer van volksvertegenwoordigers, houdende opname in de beleidsnota van de lijst van wetten waarvoor nog niet alle vereiste uitvoeringsmaatregelen zijn genomen en houdende opheffing van de verplichting om die lijst en de wijze waarop gevolg wordt gegeven aan de door de Kamer aangenomen resoluties voor te leggen aan de Conferentie van voorzitters.',
    ['chamber', 55, 2145, '001', 'fr'] => "Proposition modifiant le Règlement de la Chambre des représentants, en vue de faire figurer dans la note de politique la liste des lois qui n'ont pas encore fait l'objet de toutes les mesures d'exécution requises et de supprimer l'obligation de présenter à la Conférence des présidents cette liste et les mesures prises pour donner suite aux résolutions adoptées par la Chambre.",
    ['chamber', 55, 2353, '001', 'nl'] => 'Voorstel tot wijziging van het Reglement van de Kamer van volksvertegenwoordigers, wat betreft de spreektijd in de plenaire vergadering voor voorstellen van resolutie en voorstellen tot verwerping van wetsontwerpen en wetsvoorstellen.',
    ['chamber', 55, 2353, '001', 'fr'] => "Proposition de modification du Règlement de la Chambre des représentants en ce qui concerne le temps de parole imparti en séance plénière à l'examen des propositions de résolution et des propositions de rejet de projets ou de propositions de loi."
  }.freeze

  # A record's title as it is shown: its fiche's where DOCUMENT_TITLE_CORRECTIONS names the record, else the stored one.
  # A row that lacks a key (no legislature or language read) is shown with its stored title.
  def self.document_title(document)
    key = [document[:parliament].to_s, document[:legislature].to_i, document[:dossier_number].to_s.to_i,
           document[:document_number].to_s, document[:language].to_s]
    DOCUMENT_TITLE_CORRECTIONS.fetch(key, document[:title])
  end

  def parliamentary_document_type(document)
    corrected = ParliamentaryHelper.document_type_correction(document)
    return corrected if corrected

    type = document[:document_type].to_s
    return type unless document[:document_number].to_s == '001' && TITLE_RETYPED_TYPES.include?(type)

    title = clean_parliamentary_title_display(document[:title], document[:dossier_number])
    named = TITLE_DOCUMENT_TYPES.find { |_, pattern| title.match?(pattern) }&.first
    return named if named
    return '' if title.match?(TITLE_PROPOSAL)
    if type == 'resolutie' && document[:parliament].to_s == 'chamber' &&
       ParliamentaryHelper.own_proposal_heading?(ParliamentaryHelper.document_opening(document))
      return 'voorstel van resolutie'
    end

    type
  end

  # Walloon PDF covers print the same docket on both sides. Extractors also
  # insert spaces between arbitrary groups of letters in the masthead.
  WALLOON_COVER_DOCKET = /\d+[[:blank:]]+\(\d{4}[-–]\d{4}\)[[:blank:]]+[–—-][[:blank:]]+N[°º][[:blank:]]*\d+(?i:bis|ter)?(?:[[:blank:]]+(?i:annexe)[[:blank:]]+\d+(?i:bis|ter)?)?/
  # Match only an entire French month on the cover date line, including letter spacing.
  WALLOON_COVER_MONTH = Regexp.union(%w[JANVIER FÉVRIER MARS AVRIL MAI JUIN JUILLET AOÛT SEPTEMBRE OCTOBRE NOVEMBRE DÉCEMBRE].map do |month|
    Regexp.new(month.chars.join('[[:blank:]]*'))
  end)
  WALLOON_COVER_YEAR = /\d(?:[[:blank:]]*\d){3}/
  WALLOON_COVER_DAY = /(?:0[[:blank:]]*)?[1-9]|[12][[:blank:]]*\d|3[[:blank:]]*[01]/
  WALLOON_COVER_PREFIX = /
    \A[[:space:]]*
    (?<dockets>(?:#{WALLOON_COVER_DOCKET}[[:space:]]+)*)
    #{'PARLEMENTWALLON'.chars.join('[[:blank:]]*')}[[:blank:]]*$
    (?:\n[[:space:]]*#{'SESSION'.chars.join('[[:blank:]]*')}
       [[:blank:]]+(?<session>#{WALLOON_COVER_YEAR}[[:blank:]]*[-–][[:blank:]]*#{WALLOON_COVER_YEAR})[[:blank:]]*$)?
    (?:\n[[:space:]]*(?<day>#{WALLOON_COVER_DAY})[[:blank:]]+
       (?<month>#{WALLOON_COVER_MONTH})[[:blank:]]+(?<year>#{WALLOON_COVER_YEAR})[[:blank:]]*$)?
  /x

  # Clean parliamentary document content for the show page.
  def clean_parliamentary_content(content, target_language: nil)
    return '' if content.blank?

    lang = target_language || (I18n.locale == :nl ? 'nl' : 'fr')

    # Step -1 (owner's repair request of 2026-10-21): the control characters
    # and the page-2 party legend the extraction's column clip left in stored
    # rows ("N-VA\b" / ":" / "Nieuw-Vlaamse Alliantie", DOC 56 1817/001).
    content = strip_party_legend(content.gsub(CONTROL_CHARACTERS, '').split("\n")).join("\n")
    content = content.sub(WALLOON_COVER_PREFIX) do
      cover = ::Regexp.last_match
      headings = cover[:dockets].scan(WALLOON_COVER_DOCKET).uniq { |reference| reference.downcase.scan(/\d+|bis|ter/) }
      headings << 'PARLEMENT WALLON'
      headings << "SESSION #{cover[:session].gsub(/[[:blank:]]/, '')}" if cover[:session]
      headings << cover.values_at(:day, :month, :year).map { |part| part.gsub(/[[:blank:]]/, '') }.join(' ') if cover[:month]
      headings.join("\n\n")
    end
    # A commentary heading the column wrapped ("TOELICHTING" / "BIJ DE
    # ARTIKELEN") is one line again, so the duplicate-line rule below cannot
    # take its first word for a repeated running header.
    content = content.gsub(/^[ \t]*(TOELICHTING|COMMENTAAR|COMMENTAIRE)[ \t]*\n[ \t]*(BIJ DE ARTIKELEN|DES ARTICLES)[ \t]*$/i, '\1 \2')

    # Nothing is cut at a late heading (owner's repair request of 2026-10-21).
    # The display used to end the text at the first legal-technical-note marker
    # past 40% of it: "BIJ DE ARTIKELEN" opening a line dropped the commentary
    # and the operative text of DOC 56 1817/001, and a standalone "OPMERKINGEN"
    # or "OBSERVATIONS", which also heads ordinary observations, dropped every
    # article after it (Sol 18:06:09). A heading and its position are no proof
    # of an appendix that may go, and the legal service's note is source text.

    # Step 0.5: Collapse spaced-out OCR text (e.g. "K A M E R" → "KAMER")
    collapsed = collapse_spaced_text(content)

    # Step 1: Filter out wrong-language paragraphs
    filtered = filter_bilingual_content(collapsed, lang)

    # Step 2: Line-level cleanup
    lines = filtered.lines.map(&:rstrip)
    cleaned_lines = []

    # Line-level language indicators for catching interleaved bilingual lines
    target_indicators = lang == 'fr' ? FRENCH_INDICATORS : DUTCH_INDICATORS
    opposing_indicators = lang == 'fr' ? DUTCH_INDICATORS : FRENCH_INDICATORS

    lines.each do |line|
      stripped = line.strip

      # Keep blank lines (preserve paragraph spacing from PDF)
      if stripped.empty?
        cleaned_lines << '' unless cleaned_lines.last == ''
        next
      end

      # Repeated legal wording stays in source order; the existing header,
      # metadata and line-language filters remain unchanged below.

      # Skip noise
      next if skip_header_line?(stripped)
      next if skip_metadata_line?(stripped)
      next if skip_running_doc_header?(stripped)

      # Line-level language filter: catch single lines that are clearly wrong language.
      # Only applies to lines >40 chars with strong opposing signal (4+ indicators, 3:1 ratio).
      if stripped.length > 40
        words = stripped.downcase.scan(LANGUAGE_WORD)
        t_hits = words.count { |w| target_indicators.include?(w) }
        o_hits = words.count { |w| opposing_indicators.include?(w) }
        if (t_hits + o_hits) >= 4 && o_hits > t_hits * 3
          next # Skip clearly wrong-language line
        end
      end
      # Ensure HOOFDSTUK / CHAPITRE lines start a new paragraph.
      # These are chapter headings in parliamentary documents that need their
      # own paragraph block for the HTML formatter to detect them as headings.
      cleaned_lines << '' if stripped.match?(/\A(?:HOOFDSTUK|CHAPITRE)\s+\d/i) && cleaned_lines.last != ''

      # Ensure amendment numbers start a new paragraph: "Nr. 1 VAN DE DAMES..."
      cleaned_lines << '' if stripped.match?(/\ANr\.\s*\d+\s+VAN\s/) && cleaned_lines.last != ''

      # Ensure article headings start a new paragraph: "Art. 3", "Art.5", "Artikel 1"
      cleaned_lines << '' if stripped.match?(/\AArt(?:ikel)?\.?\s*\d/i) && cleaned_lines.last != ''

      # Ensure section labels start a new paragraph: "VERANTWOORDING", "TOELICHTING", etc.
      if stripped.match?(/\A(?:VERANTWOORDING|TOELICHTING|COMMENTAIRE|JUSTIFICATION|DÉVELOPPEMENTS|RÉSUMÉ|SAMENVATTING)\z/i) && cleaned_lines.last != ''
        cleaned_lines << ''
      end

      # Ensure author name blocks start a new paragraph.
      # Pattern: "'Firstname LASTNAME (PARTY)" or "Firstname LASTNAME (PARTY)"
      if stripped.match?(/\A['\u2018]?[A-ZÉÈÊÀÂ][a-zéèêëàâäùûüôöîïç]+\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]{2,}(?:\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]+)*\s*\([A-Za-z\s\-.]+\)\s*\z/)
        # Only if previous line was NOT also an author name (group them together)
        prev = cleaned_lines.last&.strip
        cleaned_lines << '' if !prev&.match?(/\A['\u2018]?[A-ZÉÈÊÀÂ][a-zéèêëàâäùûüôöîïç]+\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]{2,}/) && cleaned_lines.last != ''
      end

      cleaned_lines << line
    end

    # Step 3: Post-processing
    result = cleaned_lines.join("\n")

    # Fix hyphenation artifacts from PDF line breaks:
    # "woon-\nplaats" -> "woonplaats"
    result.gsub!(/([a-zéèêëàâäùûüôöîïç])-\n([a-zéèêëàâäùûüôöîïç])/, '\1\2')

    # Ensure structural markers have paragraph breaks (double newline) on both sides.
    # These patterns match lines that start with structural markers but only have
    # single newlines around them (from PDF extraction).

    # Section labels: ensure blank line after (they already have blank before from line-level rules)
    result.gsub!(/\n((?:VERANTWOORDING|TOELICHTING|COMMENTAIRE|JUSTIFICATION|DÉVELOPPEMENTS|RÉSUMÉ|SAMENVATTING)\s*)\n(?!\n)/) do
      "\n#{::Regexp.last_match(1)}\n\n"
    end

    # Amendment numbers: ensure blank line before AND after "Nr. X VAN DE..."
    # The Nr. header line ends at the next \n, so match the full line.
    result.gsub!(/(?<!\n)\n(Nr\.\s*\d+\s+VAN\s[^\n]*)\n(?!\n)/) do
      "\n\n#{::Regexp.last_match(1)}\n\n"
    end

    # Article headings: ensure blank line before AND after short "Art. 3" / "Art.5" lines
    # Only add blank after if the Art. line is short (< 60 chars) - meaning it's a standalone
    # article indicator, not "Art.5 De bepaling onder 6°..." (which is body text starting with Art.)
    result.gsub!(/\n(Art(?:ikel)?\.?\s*\d+[^\n]{0,50})\n(?!\n)/) do
      art_line = ::Regexp.last_match(1)
      if art_line.strip.length < 60
        "\n\n#{art_line}\n\n"
      else
        "\n\n#{art_line}\n"
      end
    end

    # Author name lines: ensure blank line before first author in a block
    # Pattern: "Firstname LASTNAME (PARTY)" optionally with leading quote
    result.gsub!(/(?<!\n)\n(['\u2018]?[A-ZÉÈÊÀÂ][a-zéèêëàâäùûüôöîïç]+\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]{2,}(?:\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]+)*\s*\([A-Za-z\s\-.]+\)\s*)\n/) do
      "\n\n#{::Regexp.last_match(1)}\n"
    end

    # Split dense paragraphs at inline section headers by injecting blank lines
    # before patterns like "II. - INLEIDENDE UITEENZETTINGEN" or "A. Vragen"
    # Case 1: Preceded by sentence-ending punctuation
    result.gsub!(/([.;:!?,])\s+((?:[IVXLC]+[.,)] ?\s*[-–]?\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]{2,}))/) do
      "#{::Regexp.last_match(1)}\n\n#{::Regexp.last_match(2)}"
    end
    # Case 2: Preceded by lowercase word or digit (no punctuation) - word boundary before Roman numeral
    # Catches: "DOC 55 0477/001 II. – INLEIDENDE UITEENZETTING" and "...indienster is II. – ALGEMENE"
    # Also matches OCR-corrupted variants: Il. (lowercase L instead of I) common in PDF extraction
    # The [.,)] after the numeral is optional when followed by a dash (some OCR produces "II – ALGEMENE")
    # Uses alternation: either [.,)] with optional dash, or no punctuation with required dash
    result.gsub!(/([a-zéèêëàâäùûüôöîïç\d])\s+((?:I{1,3}|IV|VI{0,3}|IX|X{1,3}|Il{1,2}|lI{0,2}|lV)(?:[.,)]\s*[-–]?\s+|\s*[-–]\s+)[A-ZÉÈÊÀÂÙÛÔÎÇ])/) do
      "#{::Regexp.last_match(1)}\n\n#{::Regexp.last_match(2)}"
    end
    # Case 4: Numbered section headers: "1 – PROCEDURE", "1. PROCEDURE",
    # "123. PROCEDURE", "12.3. PROCEDURE". The number and its title share a
    # line: across a line break, "Punt 8." ending a sentence and the heading
    # under it read as "8. WETSVOORSTEL", and the sentence lost its number to a
    # paragraph of its own (owner's repair request of 2026-10-21).
    result.gsub!(/([.;:!?,a-zéèêëàâä])\s+(\d{1,3}(?:\.\d{1,3})*[ \t]*[-–.][ \t]+[A-ZÉÈÊÀÂ]{2,})/) do
      "#{::Regexp.last_match(1)}\n\n#{::Regexp.last_match(2)}"
    end
    # Case 3: Letter-labeled inline sections after punctuation: "...opgenomen. A. Vragen"
    result.gsub!(/([.;:!?])\s+([A-Z][.)]\s+[A-ZÉÈÊÀ][a-zéèêëàâä])/) do
      "#{::Regexp.last_match(1)}\n\n#{::Regexp.last_match(2)}"
    end
    # Case 5: Inline article headings: "...aangenomen. Art. 4 Dit artikel..."
    # Also handles "Art.5", "Artikel 4", standalone or after any text
    result.gsub!(/([.);:!?"\u201D])\s+(Art(?:ikel)?\.?\s*\d+)/) do
      "#{::Regexp.last_match(1)}\n\n#{::Regexp.last_match(2)}"
    end
    # Case 6: Amendment numbers inline: "...(N-VA) Nr. 2 VAN DE DAMES..."
    # Can appear after closing paren (party label), period, or quote
    result.gsub!(/([.);:!?"\u201D])\s+(Nr\.\s*\d+\s+VAN\s)/) do
      "#{::Regexp.last_match(1)}\n\n#{::Regexp.last_match(2)}"
    end
    # Case 7: Numbered list markers from Belgian legislation: "...voorwaarden. 1° een duidelijke..."
    # Also handles "...garantievoorwaarden." 1° or after colon
    result.gsub!(/([.);:!?"\u201D])\s+(\d{1,2}°\s)/) do
      "#{::Regexp.last_match(1)}\n\n#{::Regexp.last_match(2)}"
    end
    # Case 8: Section labels that start new blocks: "VERANTWOORDING", "TOELICHTING"
    result.gsub!(/([.);:!?"\u201D])\s+(VERANTWOORDING|TOELICHTING|COMMENTAIRE|JUSTIFICATION|DÉVELOPPEMENTS)\b/) do
      "#{::Regexp.last_match(1)}\n\n#{::Regexp.last_match(2)}"
    end
    # Case 9: Author name blocks inline: "...definitie. 'Anneleen VAN BOSSUYT (N-VA)"
    # Pattern: optional leading quote + Firstname + UPPERCASE LASTNAME + (PARTY)
    result.gsub!(/([.);:!?"\u201D])\s+(['\u2018\u201C]?[A-ZÉÈÊÀÂ][a-zéèêëàâäùûüôöîïç]+\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]{2,}(?:\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]+)*\s*\([A-Za-z\-.]+\))/) do
      "#{::Regexp.last_match(1)}\n\n#{::Regexp.last_match(2)}"
    end
    # Split at all-caps inline headings: "...judiciaire. DÉVELOPPEMENTS MESDAMES..."
    # Skip HOOFDSTUK/CHAPITRE - these are handled by the final-step regex below.
    source = result.dup
    result.gsub!(/([.;:!?])\s+([A-ZÉÈÊÀÂÙÛÔÎÇ]{4,}(?:\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]{2,})*)\s/) do
      # The punctuation is read first: the gsub calls below replace the match
      # data, and reading it after them dropped the period or colon before
      # every heading (owner's repair request of 2026-10-21).
      punctuation = ::Regexp.last_match(1)
      word_block = ::Regexp.last_match(2)
      full_match = ::Regexp.last_match(0) # Preserve original text (including any \n\n paragraph breaks)
      start = ::Regexp.last_match.begin(0)
      next full_match if word_block.match?(/\A(?:HOOFDSTUK|CHAPITRE)/)

      # The period of a section number that opens its line ("1. PROCEDURE",
      # "123. PROCEDURE", "12.3. PROCEDURE") is no sentence end: the number
      # stays with its title, and only the text after the title goes to a
      # paragraph of its own.
      lead = source[[start - 16, 0].max...start]
      line = if lead.include?("\n")
               lead[(lead.rindex("\n") + 1)..]
             elsif start <= 16
               lead
             end
      numbered = punctuation == '.' && line&.match?(/\A[ \t]*\d{1,3}(?:\.\d{1,3})*\z/)

      # Only split if the block is a short heading (< 60 chars, > 75% uppercase)
      alpha = word_block.gsub(/[^a-zA-ZÀ-ÖØ-öø-ÿ]/, '')
      upper_r = alpha.empty? ? 0 : alpha.gsub(/[^A-ZÀ-ÖØ-Ý]/, '').length.to_f / alpha.length
      if upper_r > 0.75 && word_block.length < 60
        numbered ? "#{punctuation} #{word_block}\n\n" : "#{punctuation}\n\n#{word_block}\n\n"
      else
        "#{punctuation} #{word_block} "
      end
    end

    # Step 4: Rejoin headings that were split across lines by PDF extraction.
    # This must happen AFTER all splitting to repair broken headings.
    lines_arr = result.split("\n")
    rejoined = []
    i = 0
    while i < lines_arr.length
      line = lines_arr[i]

      # Find the next non-empty line (may be adjacent or separated by blank lines)
      next_non_empty_idx = nil
      blank_count = 0
      j = i + 1
      while j < lines_arr.length
        if lines_arr[j].strip.empty?
          blank_count += 1
          j += 1
        else
          next_non_empty_idx = j
          break
        end
      end

      if !line.strip.empty? && next_non_empty_idx
        stripped_line = line.strip
        stripped_next = lines_arr[next_non_empty_idx].strip

        # Case A: Dangling conjunction at end of all-caps heading.
        # "ARTIKELSGEWIJZE BESPREKING EN" + [blank?] + "STEMMINGEN ..." → join
        if blank_count <= 1 &&
           stripped_line.match?(/\A[A-ZÉÈÊÀÂÙÛÔÎÇ].*\s+(?:EN|ET|DE|DES|OF|OU|DER|VAN|DU)\z/) &&
           stripped_next.match?(/\A[A-ZÉÈÊÀÂÙÛÔÎÇ]{3,}/)
          rejoined << "#{stripped_line} #{stripped_next}"
          i = next_non_empty_idx + 1
          # Also skip a blank line that may follow
          i += 1 if lines_arr[i] && lines_arr[i].strip.empty?
          next
        end

        # NOTE: HOOFDSTUK/CHAPITRE is handled by the final-step regex at the
        # end of this method, not by the rejoin loop.
      end

      rejoined << line
      i += 1
    end
    result = rejoined.join("\n")

    # Consolidate excessive blank lines (max 2 in a row)
    result.gsub!(/\n{4,}/, "\n\n\n")

    # Final step: Ensure HOOFDSTUK/CHAPITRE headings are their own paragraphs.
    # This runs LAST so nothing else can consume the paragraph breaks.
    result = chapter_headings_apart(result)

    # Re-consolidate after HOOFDSTUK splitting
    result.gsub!(/\n{4,}/, "\n\n\n")
    result.strip
  end

  CHAPTER_HEADING = /((?:HOOFDSTUK|CHAPITRE)\s+\d+)\s+/i
  CHAPTER_BLANK_BYTES = [' '.ord, "\t".ord].freeze
  CHAPTER_NEWLINE_BYTE = "\n".ord

  # A "HOOFDSTUK n" or "CHAPITRE n" that follows other text on its line goes to a paragraph of its own, together with
  # the blanks before it and the white space after it. This is gsub(/(?<=.)[ \t]*(heading)\s+/i), read from the
  # heading backwards. That pattern could begin at any character, so the engine tried it at every position of the
  # text: about 0.3 microseconds a character, 1.3 s for one search over a Walloon budget document of 4.6 MB, against
  # the application's limit of one second for a regular expression. The document's page failed on production
  # (2026-12-06 21:37Z, document 147813). The heading alone is found by its first letters: 0.04 s for the same text.
  # The offsets are bytes, so that a long text is not counted from its start at every step: a blank, a tab and a
  # newline are one byte each in UTF-8 and never a part of another character.
  def chapter_headings_apart(text)
    out = nil
    copied = 0
    from = 0
    while text.byteindex(CHAPTER_HEADING, from)
      match = ::Regexp.last_match
      heading_at, match_end = match.byteoffset(0)
      start = heading_at
      start -= 1 while start > copied && CHAPTER_BLANK_BYTES.include?(text.getbyte(start - 1))
      # The pattern asked for a character before the match, on the same line.
      start += 1 if start.zero? || text.getbyte(start - 1) == CHAPTER_NEWLINE_BYTE
      if start > heading_at
        from = match.byteoffset(1).last
        next
      end

      out ||= String.new(capacity: text.bytesize, encoding: text.encoding)
      out << text.byteslice(copied, start - copied) << "\n\n" << match[1] << "\n\n"
      copied = from = match_end
    end
    return text unless out

    out << text.byteslice(copied, text.bytesize - copied)
  end

  # Filter bilingual content, keeping only paragraphs in the target language.
  # Uses stopword frequency to classify each paragraph block.
  #
  # @param text [String] Raw text potentially containing both NL and FR
  # @param target_lang [String] 'nl' or 'fr'
  # @return [String] Filtered text with only target-language paragraphs
  def filter_bilingual_content(text, target_lang = 'nl')
    return text if text.blank?

    target_lang = target_lang.to_s.downcase
    target_indicators = target_lang == 'fr' ? FRENCH_INDICATORS : DUTCH_INDICATORS
    opposing_indicators = target_lang == 'fr' ? DUTCH_INDICATORS : FRENCH_INDICATORS

    # Split into paragraph blocks (separated by 1+ blank lines)
    paragraphs = text.split(/\n\s*\n/)
    kept = []

    paragraphs.each do |para|
      stripped = para.strip
      next if stripped.empty?

      # Always strip bilingual header lines (both languages in one line)
      lines = stripped.lines.map(&:strip).reject(&:empty?)
      filtered_lines = lines.reject { |line| bilingual_header?(line) }
      next if filtered_lines.empty?

      filtered_para = filtered_lines.join("\n")

      # Short paragraphs (< 20 chars): keep by default (numbers, titles, etc.)
      if filtered_para.length < 20
        kept << filtered_para
        next
      end

      # Score the paragraph
      words = filtered_para.downcase.scan(LANGUAGE_WORD)
      target_score = words.count { |w| target_indicators.include?(w) }
      opposing_score = words.count { |w| opposing_indicators.include?(w) }

      # A French parliamentary question heading with a printed page leader
      # and a French speaker label identifies a table-of-contents entry even
      # when names such as Van Walle outweigh the language indicator words.
      if %w[nl fr].include?(target_lang) && (target_score - opposing_score).abs <= 1 &&
         filtered_para.match?(/\AQuestion (?:urgente|d[’']actualité) de (?:Mmes?\b|MM?\.)\s+.+?(?:\.{3,}|…+)\s*\d+\s+Intervenants?\s*:\s*(?:Mmes?\b|MM?\.)\s+/mi)
        kept << filtered_para if target_lang == 'fr'
        next
      end

      # In a contents list, names can account for the entire difference
      # between the language scores (for example the "Van" in "Van de Putte").
      # The printed label and honorific distinguish such nearly tied entries.
      if (target_score - opposing_score).abs <= 1 && filtered_para.match?(/(?:\.{3,}|…+)\s*\d+\z/)
        list_language = case filtered_para
                        when /\AIntervenants\s*:\s*(?:Mmes?\b|MM?\.)\s+/i then 'fr'
                        when /\ASprekers\s*:\s*(?:mevrouw|de heer|de voorzitter)\s+/i then 'nl'
                        end
        if list_language && %w[nl fr].include?(target_lang)
          kept << filtered_para if target_lang == list_language
          next
        end
      end

      # Keep paragraph if:
      # - Target score >= opposing score (ties kept = safe default)
      # - Or paragraph is too short for reliable detection (< 5 indicator hits total)
      total_hits = target_score + opposing_score
      kept << filtered_para if total_hits < 3 || target_score >= opposing_score
      # else: paragraph is predominantly in the wrong language → dropped
    end

    kept.join("\n\n")
  end

  # Convert cleaned parliamentary text to structured HTML.
  # Detects section headers, numbered points, and wraps paragraphs in <p> tags.
  # Reuses section-detection logic from clean_jurisprudence_full_text.
  #
  # @param text [String] Cleaned plain text (output of clean_parliamentary_content)
  # @return [String] HTML-safe structured content
  def format_parliamentary_html(text)
    return '' if text.blank?

    paragraphs = text.split(/\n\s*\n/)
    html_parts = []
    in_bullet_list = false
    contents_state = nil

    paragraphs.each do |para|
      stripped = para.strip
      next if stripped.empty?

      lines = stripped.lines.map(&:strip).reject(&:empty?)

      # Do not discard a line solely because it contains dots.
      # Abbreviation definitions and contact details can be legal source text.
      # Keep these blocks; text patterns alone do not establish boilerplate.
      next if lines.empty?

      # Check if this paragraph is a heading
      first_line = lines.first

      contents_heading = first_line.match?(/\A(?:inhoud(?:stafel|sopgave)?|sommaire|table des matières|inhaltsverzeichnis|(?:table of )?contents)\s*:?\z/i)
      # Some Flemish contents pages put the page-number heading in its own block.
      if contents_state == :heading && stripped == 'Blz.'
        contents_state = :page_label
        html_parts << tag.p(stripped, class: 'mb-1 text-end text-sm font-medium')
        next
      end

      if contents_heading || contents_state
        contents = parliamentary_contents_list(contents_heading ? lines.drop(1) : lines)
        contents_state = contents_heading && lines.one? ? :heading : nil
        if contents
          contents_state = :entries
          html_parts << '</ul>' if in_bullet_list
          in_bullet_list = false
          html_parts << tag.h4(first_line, class: 'text-sm font-bold text-gray-800 dark:text-gray-200 mt-5 mb-2 uppercase') if contents_heading
          html_parts << contents
          next
        end
      end

      # --- Heading extraction for multi-line paragraphs or single long lines ---
      # If the first line looks like a heading but the paragraph has more content,
      # extract the heading and process remaining text as separate body text.
      # Also handles single very long lines where heading+body were joined by space.
      if lines.length > 2 || (lines.length >= 1 && first_line.length > 150 && first_line.match?(/\A(?:[IVXLC]+[.,)]|[A-ZÉÈÊÀÂÙÛÔÎÇ]{3,}|\d{1,2}\s*[-–.]|[A-Z][.)])\s/))
        heading_match = false
        heading_text = nil
        heading_size = nil

        # Roman numeral at start: "II, - INLEIDENDE UITEENZETTINGEN"
        if first_line.match?(/\A[IVXLC]+[.,)]\s*[-–]?\s*[A-ZÉÈÊÀÂÙÛÔÎÇ]/)
          alpha = first_line.gsub(/[^a-zA-ZÀ-ÖØ-öø-ÿ]/, '')
          upper_r = alpha.empty? ? 0 : alpha.gsub(/[^A-ZÀ-ÖØ-Ý]/, '').length.to_f / alpha.length
          if first_line.length < 80 && (upper_r > 0.6 || first_line.length < 50)
            # Short heading on its own line - use directly
            heading_text = first_line.strip
            remaining_lines = lines[1..]
            heading_match = true
          elsif first_line.match(/\A([IVXLC]+[.,)]\s*[-–]?\s+[A-ZÉÈÊÀÂÙÛÔÎÇ\s\-']+?)(\s+(?:De|Het|Le|La|Les|Een|The|Dit|Bij|Op|In|Van|Voor|Kan|Wat|Zij|Er|Om|Aan|Uit|Met|Dat|Zal|Zij|Ter|Als|Hoe|Wij|Nog|Mag|Wel|Ook)\s)/)
            # Long line with heading+body - extract via transition word
            heading_text = ::Regexp.last_match(1).strip
            rest = ::Regexp.last_match(2).lstrip + first_line[(::Regexp.last_match(1).length + ::Regexp.last_match(2).length)..]
            remaining_lines = [rest] + lines[1..]
            heading_match = true
          end
        end

        # Numbered section: "1 – PROCEDURE 'Aanvankelijk..."
        if !heading_match && first_line.match?(/\A\d{1,2}\s*[-–.]\s+[A-ZÉÈÊÀÂ]/)
          if first_line.match(/\A(\d{1,2}\s*[-–.]\s+[A-ZÉÈÊÀÂÙÛÔÎÇ\s\-']+?)(\s+['\u2018\u201C(A-Z][a-zéèêëàâä])/)
            heading_text = ::Regexp.last_match(1).strip
            rest = first_line[(::Regexp.last_match(1).length)..]
            remaining_lines = [rest.lstrip] + lines[1..]
            heading_match = true
          elsif first_line.match(/\A(\d{1,2}\s*[-–.]\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]{2,}(?:\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]{2,})*)/)
            candidate = ::Regexp.last_match(1).strip
            if candidate.length < 60
              heading_text = candidate
              rest = first_line[(candidate.length)..]
              remaining_lines = [rest.lstrip] + lines[1..]
              heading_match = true
            end
          end
        end

        # Letter-labeled: "A. Vragen en opmerkingen van de leden Mevrouw..."
        if !heading_match && first_line.match?(/\A[A-Z][.)]\s+[A-ZÉÈÊÀ]/) && first_line.match(/\A([A-Z][.)]\s+[A-Za-zéèêëàâäùûüôöîïç\s]+?)(\s+(?:De|Het|Le|La|Les|Mevrouw|Mijnheer|Mevr\.|Mr\.|De heer)\s)/)
          heading_text = ::Regexp.last_match(1).strip
          rest = ::Regexp.last_match(2).lstrip + first_line[(::Regexp.last_match(1).length + ::Regexp.last_match(2).length)..]
          remaining_lines = [rest] + lines[1..]
          heading_match = true
        end

        # All-caps heading at start: "TOELICHTING DAMES EN HEREN" or "RÉSUMÉ"
        if !heading_match && first_line.match?(/\A[A-ZÉÈÊÀÂÙÛÔÎÇ]{3,}/)
          alpha = first_line.gsub(/[^a-zA-ZÀ-ÖØ-öø-ÿ]/, '')
          upper_r = alpha.empty? ? 0 : alpha.gsub(/[^A-ZÀ-ÖØ-Ý]/, '').length.to_f / alpha.length
          if first_line.length < 80 && upper_r > 0.75 && first_line.match?(/[A-Z]{3,}/)
            # Short all-caps heading on its own line. The source's punctuation
            # stays in it. One closing mark does not count toward its length:
            # "ABC:" is a label and "ABC::" a heading, as when that mark was deleted.
            heading_text = first_line.strip
            heading_size = heading_text.sub(/[,;:]\z/, '').length
            remaining_lines = lines[1..]
            heading_match = true
          elsif (caps_md = first_line.match(/\A([A-ZÉÈÊÀÂÙÛÔÎÇ][A-ZÉÈÊÀÂÙÛÔÎÇ\s,;:\-'.]{3,}?[,.]?)\s+([A-Z][a-zéèêëàâäùûüôöîïç])/))
            # Long line: split at uppercase-to-mixed-case transition
            candidate = caps_md[1].strip
            caps_body = caps_md[2]
            c_alpha = candidate.gsub(/[^a-zA-ZÀ-ÖØ-öø-ÿ]/, '')
            c_upper_r = c_alpha.empty? ? 0 : c_alpha.gsub(/[^A-ZÀ-ÖØ-Ý]/, '').length.to_f / c_alpha.length
            if c_upper_r > 0.75 && candidate.length >= 5 && candidate.length < 80
              heading_text = candidate
              rest = first_line[(first_line.index(caps_body))..] || ''
              remaining_lines = [rest] + lines[1..]
              heading_match = true
            end
          end
        end

        # Fallback: Roman numeral or numbered sections where specific word list didn't match
        # Split at uppercase-to-mixed-case transition
        if !heading_match && first_line.match?(/\A(?:[IVXLC]+[.,)]|\d{1,2}\s*[-–.])\s/) && first_line.match(/\A((?:[IVXLC]+[.,)]|\d{1,2}\s*[-–.])\s*[-–]?\s+[A-ZÉÈÊÀÂÙÛÔÎÇ][A-ZÉÈÊÀÂÙÛÔÎÇ\s\-']*[A-ZÉÈÊÀÂÙÛÔÎÇ])\s+([A-Z][a-zéèêëàâäùûüôöîïç])/)
          candidate = ::Regexp.last_match(1).strip
          if candidate.length < 80
            heading_text = candidate
            rest = first_line[(first_line.index(::Regexp.last_match(2)))..]
            remaining_lines = [rest] + lines[1..]
            heading_match = true
          end
        end

        if heading_match && heading_text && (heading_size || heading_text.length) > 3
          if in_bullet_list
            html_parts << '</ul>'
            in_bullet_list = false
          end
          escaped = ERB::Util.html_escape(heading_text)
          html_parts << "<h3 class=\"text-base font-bold text-gray-900 dark:text-white mt-6 mb-2\">#{escaped}</h3>"
          # Re-process remaining lines as a new paragraph
          remaining_text = remaining_lines.reject(&:empty?).join(' ')
          unless remaining_text.strip.empty?
            escaped_body = ERB::Util.html_escape(remaining_text.strip)
            escaped_body = escaped_body.gsub(/«([^»]+)»/, '<em>«\1»</em>')
            html_parts << "<p class=\"mb-3\">#{escaped_body}</p>"
          end
          next
        end
      end

      # Roman numeral + section title: "I. RECHTSPLEGING" / "II. - INLEIDENDE UITEENZETTINGEN"
      if lines.length <= 2 && first_line.match?(/\A[IVXLC]+[.)]\s*[-–]?\s*[A-ZÉÈÊÀÂÙÛÔÎÇ]/)
        alpha = first_line.gsub(/[^a-zA-ZÀ-ÖØ-öø-ÿ]/, '')
        upper_r = alpha.empty? ? 0 : alpha.gsub(/[^A-ZÀ-ÖØ-Ý]/, '').length.to_f / alpha.length
        if upper_r > 0.6 || first_line.length < 60
          if in_bullet_list
            html_parts << '</ul>'
            in_bullet_list = false
          end
          escaped = ERB::Util.html_escape(lines.join(' '))
          html_parts << "<h3 class=\"text-base font-bold text-gray-900 dark:text-white mt-6 mb-2\">#{escaped}</h3>"
          next
        end
      end

      # All-caps section titles (standalone short lines): "DÉVELOPPEMENTS", "RÉSUMÉ"
      if lines.length == 1 && first_line.length >= 5 && first_line.length < 80
        alpha = first_line.gsub(/[^a-zA-ZÀ-ÖØ-öø-ÿ]/, '')
        upper_r = alpha.empty? ? 0 : alpha.gsub(/[^A-ZÀ-ÖØ-Ý]/, '').length.to_f / alpha.length
        if upper_r > 0.75 && first_line.match?(/[A-Z]{3,}/)
          if in_bullet_list
            html_parts << '</ul>'
            in_bullet_list = false
          end
          escaped = ERB::Util.html_escape(first_line)
          html_parts << "<h4 class=\"text-sm font-bold text-gray-800 dark:text-gray-200 mt-5 mb-2 uppercase\">#{escaped}</h4>"
          next
        end
      end

      # Letter-labeled sections: "A. Vragen en opmerkingen van de leden"
      if lines.length <= 2 && first_line.match?(/\A[A-Z][.)]\s+[A-ZÉÈÊÀ]/) && first_line.length < 100
        if in_bullet_list
          html_parts << '</ul>'
          in_bullet_list = false
        end
        escaped = ERB::Util.html_escape(lines.join(' '))
        html_parts << "<h4 class=\"text-sm font-semibold text-gray-800 dark:text-gray-200 mt-4 mb-2\">#{escaped}</h4>"
        next
      end

      # Article headings: "Art. 1." / "Artikel 1." / "ARTICLE UNIQUE" / "ARTIKEL 1"
      if lines.length <= 2 && first_line.match?(/\A(?:Art(?:ikel|icle)?\.?\s*\d+|ARTICLE\s+\w+|ARTIKEL\s+\d+)/i)
        if in_bullet_list
          html_parts << '</ul>'
          in_bullet_list = false
        end
        escaped = ERB::Util.html_escape(lines.join(' '))
        html_parts << "<p class=\"mt-4 mb-1\"><strong>#{escaped}</strong></p>"
        next
      end

      # A preamble followed only by bullet items can use the list branch.
      # If prose follows a bullet, keep the whole block in the paragraph path
      # below rather than dropping its non-bullet lines.
      bullet_lines = lines.grep(/\A[-–•►]\s/)
      first_bullet_index = lines.index { |line| line.match?(/\A[-–•►]\s/) }
      bullet_only_tail = first_bullet_index && lines[first_bullet_index..].all? { |line| line.match?(/\A[-–•►]\s/) }
      if bullet_lines.length.positive? && bullet_lines.length >= lines.length / 2 && bullet_only_tail
        # Mixed: some lines are bullets, some are preamble
        preamble = []
        lines.each do |line|
          break if line.match?(/\A[-–•►]\s/)

          preamble << line
        end

        if preamble.any?
          if in_bullet_list
            html_parts << '</ul>'
            in_bullet_list = false
          end
          escaped = ERB::Util.html_escape(preamble.join(' '))
          html_parts << "<p class=\"mb-2\">#{escaped}</p>"
        end

        unless in_bullet_list
          # Keep the printed marker in selectable text and expose the list to
          # assistive technology even when its generated marker is suppressed.
          html_parts << '<ul role="list" class="list-none pl-6 mb-3 space-y-1">'
          in_bullet_list = true
        end

        bullet_lines.each do |line|
          html_parts << "<li>#{ERB::Util.html_escape(line)}</li>"
        end
        next
      end

      # Close any open bullet list
      if in_bullet_list
        html_parts << '</ul>'
        in_bullet_list = false
      end

      # Regular paragraph: JOIN lines with spaces (not <br>) for proper text flow
      current_para = []
      lines.each do |line|
        escaped = ERB::Util.html_escape(line)

        # Numbered points starting with capital: "1. Krachtens..."
        if line.match?(/\A\d{1,3}\.\s+[A-ZÉÈÊÀÂÙÛÔÎÇ]/) && current_para.empty?
          dot_pos = escaped.index('.')
          num_part = escaped[0..dot_pos]
          rest_part = escaped[(dot_pos + 2)..]
          current_para << "<strong>#{num_part}</strong> #{rest_part}"
        else
          current_para << escaped
        end
      end

      joined = current_para.join(' ')
      # Italicize quoted text
      joined = joined.gsub(/«([^»]+)»/, '<em>«\1»</em>')
      joined = joined.gsub(/&quot;([^&]+)&quot;/, '<em>&quot;\1&quot;</em>')

      # Split very long paragraphs at sentence boundaries for readability.
      # PDF extractions often produce single massive blocks without paragraph breaks.
      if joined.length > 600
        # Split at ". " followed by uppercase letter (sentence boundary)
        sentences = joined.split(/(?<=\.)\s+(?=[A-ZÉÈÊÀÂÙÛÔÎÇÖ"«\d])/)
        current_chunk = []
        current_len = 0
        sentences.each do |sentence|
          current_chunk << sentence
          current_len += sentence.length
          next unless current_len > 400

          html_parts << "<p class=\"mb-3\">#{current_chunk.join(' ')}</p>"
          current_chunk = []
          current_len = 0
        end
        html_parts << "<p class=\"mb-3\">#{current_chunk.join(' ')}</p>" unless current_chunk.empty?
      else
        html_parts << "<p class=\"mb-3\">#{joined}</p>"
      end
    end

    # Close any trailing open bullet list
    html_parts << '</ul>' if in_bullet_list

    html_parts.join("\n").html_safe
  end

  private

  # In a printed table of contents, a dot leader and page number end an entry.
  # Lines before that leader belong to the same title, even when it wraps in the PDF.
  def parliamentary_contents_list(lines)
    entries = []
    title = []
    lines.each do |line|
      leader = line.match(/(\.{3,}|…+)[[:blank:]]*(\d+)\z/)
      unless leader
        title << line
        next
      end

      title << leader.pre_match.strip unless leader.pre_match.blank?
      return nil if title.empty?

      cells = [
        tag.span(title.join(' '), class: 'min-w-0 wrap-anywhere'),
        tag.span(leader[1], class: 'mb-1.5 h-0 min-w-0 flex-1 overflow-hidden border-b border-dotted text-gray-400', aria: { hidden: true }),
        tag.span(leader[2], class: 'shrink-0 tabular-nums')
      ]
      entries << tag.li(safe_join(cells, ' '), class: 'flex items-end gap-2')
      title.clear
    end
    return if entries.empty? || title.any?

    tag.ul(safe_join(entries, "\n"), class: 'mb-3 list-none space-y-1 text-start')
  end

  # A judgment's blocks as the source has them (owner's repair request of
  # 2026-10-21). A block that continues the sentence of the block before joins
  # it, a paragraph number standing alone joins its text, and a heading's short
  # wrapped tail joins the heading. Lines stay lines: the HTML pass decides how
  # they render, so a heading or a masthead line inside a joined block keeps its
  # own element.
  def reflow_jurisprudence_blocks(text)
    blocks = []
    text.split(/\n{2,}/).each do |block|
      lines = attach_paragraph_numbers(block.split("\n").reject { |line| line.strip.empty? })
      next if lines.empty?

      previous = blocks.last
      if previous&.size == 1 && previous.first.strip.match?(JURISPRUDENCE_PARAGRAPH_NUMBER) && !jurisprudence_heading_line?(lines.first.strip)
        blocks.pop
        lines[0] = "#{previous.first.strip} #{lines.first.strip}"
        previous = blocks.last
      end
      if previous && jurisprudence_continues?(previous.last, lines.first)
        previous.concat(lines)
      else
        blocks << lines
      end
    end
    blocks.map { |lines| join_wrapped_heading(lines).join("\n") }.join("\n\n")
  end

  # Only demote a numbered quotation with a matching closing mark. An
  # incomplete quotation must not hide the rest of the court's sections.
  def jurisprudence_quoted_headings(lines)
    headings = Set.new
    pending = []
    opening = closing = nil
    depth = 0
    lines.each_with_index do |line, index|
      if depth.zero?
        next unless line.match?(/\A\s*[“«]\s*I\.\s+\S/)

        opening, closing = line.lstrip.start_with?('“') ? %w[“ ”] : %w[« »]
        pending << index
      elsif line.match?(/\A\s*[IVXLC]+\.\s+\S/) && !line.strip.match?(JURISPRUDENCE_INITIALS_ONLY)
        pending << index
      end
      depth += line.count(opening) - line.count(closing)
      next if depth.positive?

      headings.merge(pending) if depth.zero? && pending.length > 1
      pending.clear
      depth = 0
    end
    headings
  end

  # A numbered paragraph can follow several short titles, each isolated
  # by blank lines. Look back at most three titles from each paragraph.
  def jurisprudence_subheading_indices(lines)
    indices = Set.new
    nonblank = lines.each_index.reject { |i| lines[i].strip.empty? }
    nonblank.each_with_index do |index, position|
      following = lines[index].strip
      next unless following.match?(/\A\d{1,3}(?:\.\d{1,3})*\.\s/)

      titles = []
      position.downto([position - 2, 1].max) do |pos|
        i = nonblank[pos - 1]
        break if titles.any? && nonblank[pos] == i + 1
        break unless jurisprudence_subheading?(lines[i].strip, nil, following)

        titles << i
        prior = lines[nonblank[pos - 2]].strip if pos > 1
        next unless pos == 1 || prior.match?(JURISPRUDENCE_SENTENCE_END) || jurisprudence_heading_line?(prior)
        # A stack such as "Beoordeling" / "Eerste onderdeel" is made of
        # short labels. Do not promote a series of unfinished sentences.
        break if titles.size > 1 && titles.any? { |title| lines[title].split.size > 2 }

        indices.merge(titles)
        break
      end
    end
    indices
  end

  # A short title on a line of its own between a finished sentence and a numbered paragraph ("Ambtshalve onderzoek"
  # before "9. De substantiële ..."): a subheading, not the tail of the paragraph before (Sol 08:17:34Z). No digits, no
  # closing punctuation, at most seven words; the line before ends a sentence, or there is none.
  def jurisprudence_subheading?(line, previous, following)
    return false if line.length > 60 || line.split.size > 7 || line.match?(/\d/)
    return false unless line.match?(/\A[[:upper:]]/) && !line.match?(/[.:;,!?]['"”’»)\]]*\z/)
    return false if previous && !previous.match?(JURISPRUDENCE_SENTENCE_END)

    following.to_s.match?(/\A\d{1,3}(?:\.\d{1,3})*\.\s/)
  end

  # "1." on a line of its own, then its text on the next line of the block.
  def attach_paragraph_numbers(lines)
    lines.each_with_object([]) do |line, out|
      if out.last&.strip&.match?(JURISPRUDENCE_PARAGRAPH_NUMBER) && !jurisprudence_heading_line?(line.strip)
        out[-1] = "#{out.last.strip} #{line.strip}"
      else
        out << line
      end
    end
  end

  # A long heading the PDF wrapped, its short tail alone on the next line:
  # "VI. Toepassing ... op de Raad van" / "State". Only a heading that is
  # visibly unfinished (it ends in a word no title ends with, a comma or a
  # hyphen) or a tail that starts in lowercase continues it; a long heading
  # followed by a short sentence of the body ("IV. Onderzoek van de
  # ontvankelijkheid van het verzoek" / "Het verzoek is ontvankelijk.", Sol
  # 11:41:11) stays two things.
  def join_wrapped_heading(lines)
    return lines unless lines.size == 2

    head, tail = lines.map(&:strip)
    return lines unless jurisprudence_heading_line?(head) && head.length >= 50 && tail.length <= 60 &&
                        !head.match?(JURISPRUDENCE_SENTENCE_END) && !tail.match?(JURISPRUDENCE_BLOCK_START)

    last = head[/\S+\z/]
    unfinished = JURISPRUDENCE_CONTINUATION_WORDS.include?(last.downcase) || last.end_with?(',', '-')
    return lines unless unfinished || tail.match?(/\A[[:lower:]]/)

    ["#{head} #{tail}"]
  end

  def jurisprudence_heading_line?(line)
    return false if line.match?(JURISPRUDENCE_INITIALS_ONLY)

    line.match?(/\A[IVXLC]+\.(?:\d+\.)?\s+\S/) || (line.match?(/\A[A-Z]\.\s+[[:upper:]]/) && line.length < 60) ||
      (line.match?(/\A[A-ZÉÈÊÀÂÙÛÔÎÇÖ\s\-'.]{8,}\z/) && line.length < 80)
  end

  # Initials alone also introduce real lettered and Roman sections. Require
  # nearby comma-delimited member lines in the closing part of an opinion,
  # with an office following at least one of the names.
  def jurisprudence_opinion_members(lines)
    member = /\A\p{Lu}\.\s+\p{Lu}[\p{Lu}’' .‐‑–-]+,(?:\s+\p{Ll}.*)?\z/
    start = [lines.size - 40, 0].max
    rows = (start...lines.size).select { |i| lines[i].strip.match?(member) }
    entries = {}
    groups = rows.slice_when do |a, b|
      b - a > 4 || lines[(a + 1)...b].any? { |line| line.present? && !line.strip.match?(/\A\p{Ll}/) }
    end
    groups.each do |group|
      # Two lettered titles followed by commas can also occur together.
      # Look for a second initial on a row with a lower-case office.
      next if group.size < 2
      next unless group.any? { |i| lines[i].strip.match?(/\A\p{Lu}\.\s+\p{Lu}(?:\.|\s*[-‐‑–])[^,]*,\s+\p{Ll}/) }

      group.each { |i| entries[i] = jurisprudence_office_end(lines, i) }
      # A damaged line of initials can resemble a title. Keep its exact
      # characters in a separate paragraph without assigning a name or role.
      following = entries[group.last] + 1
      fragment = lines[following].to_s.strip
      if fragment.match?(/\A\p{Lu}\.\s+\p{Lu}[\p{P}\p{S} ]{1,6}\p{Ll}? *\d[\p{P}\p{S} ]*\z/) && fragment.match?(/[^\p{L}\d. ]/)
        entries[following] = following
        following += 1
      end
      jurisprudence_opinion_signature_labels(lines, following, entries)
    end
    jurisprudence_opinion_bilingual_signatures(lines, entries) if entries.any?
    entries
  end

  # In the closing report an honorific and an initial can look exactly like
  # two initials in the roster. Use the sentence on either side of the name
  # to distinguish the two, even within a single group of candidates.
  def jurisprudence_opinion_prose(lines, members)
    prose = Set.new
    members.each_key do |i|
      line = lines[i].strip
      next unless line.match?(/\A\p{Lu}\..*,/)

      # An initials-only fragment without an office does not justify
      # cutting the surrounding paragraph into one fragment per line.
      if line.match?(JURISPRUDENCE_INITIALS_ONLY) && members[i] == i
        prose << i
        next
      end

      previous = i - 1
      previous -= 1 while previous >= 0 && lines[previous].blank?
      # An initial and surname ending in a comma, with the office below,
      # start a separate roster row even after an isolated honorific.
      next if previous < i - 1 && line.end_with?(',')

      last = lines[previous].split.last if previous >= 0
      if last && (JURISPRUDENCE_CONTINUATION_WORDS.include?(last.downcase) || last.match?(/\A(?:heer|mevrouw|mevr\.?|dhr\.?|H{1,2}\.|M{1,2}\.|Mme\.?|Monsieur|Madame)\z/i))
        # A PDF can leave a blank between the linking word and the name.
        prose.merge((previous + 1)..i)
      elsif line.match?(/,\s+\p{Ll}.*\p{Ll}\.\s+\p{Lu}\p{Ll}/)
        prose << i
      end
    end
    jurisprudence_opinion_report_names(lines, members.keys.min, prose)
    prose
  end

  # A list introduced by a plural honorific can span more than one line.
  # A final name in the concordance sentence has no comma or office.
  def jurisprudence_opinion_report_names(lines, start, prose)
    enumeration = false
    ([start - 1, 1].max...lines.size).each do |i|
      line = lines[i].strip
      previous = lines[i - 1].strip
      first = previous.match?(/\b(?:door de|par)\z/i) && line.match?(/\A(?:HH|MM)\.\s+\p{Lu}\..*,\s+\p{Ll}/)
      further = enumeration && line.match?(/\A\p{Lu}\.\s+\p{Lu}[\p{Lu}’' .‐‑–-]+,\s+\p{Ll}/)
      final = previous.match?(/\b(?:door de|door|par|de|van)\z/i) && line.match?(/\A[MH]\.\s*\p{Lu}\.(?:-\p{Lu}\.)?\s+\p{Lu}[\p{Lu}’' ‐‑–-]+\.\z/)
      prose << i if further || final
      enumeration = (first || further) && line.match?(/,(?:\s+(?:en|et))?\z/)
    end
  end

  def jurisprudence_office_end(lines, index)
    last = index
    # When the name or first continuation ends in a comma, allow two
    # short lines. Do not join across a blank, a bullet or a sentence end.
    2.times do |offset|
      tail = lines[last + 1].to_s.strip
      break if lines[last].strip.match?(JURISPRUDENCE_SENTENCE_END)
      break if offset.positive? && !lines[index].strip.end_with?(',') && !lines[last].strip.end_with?(',')
      break unless tail.match?(/\A\p{Ll}[\p{L}’'-]*(?: +[\p{L}’'-]+){0,5}[.,;]?\z/)

      last += 1
    end
    last
  end

  def jurisprudence_opinion_entry_continues?(lines, first, last)
    ending = lines[last].strip
    return false if ending.match?(JURISPRUDENCE_SENTENCE_END)

    tail = lines[last + 1].to_s.strip
    return false if tail.empty? || tail.match?(/\A\p{Ll}[)°]\s/)
    return true if ending.end_with?(',') && tail.match?(/\A\(\p{Ll}/)

    # A wrapped role can end mid-word or continue past the short lines
    # already grouped with the member. Preserve an intervening initial.
    (first < last || ending.end_with?(',')) && tail.match?(/\A(?:\p{Ll}|\p{Lu}\.\s+\p{Ll}[\p{Ll}-]+,)/)
  end

  # Older French capitals also appear without accents. Keep both spellings
  # so an omitted accent does not consume the one permitted OCR difference.
  OPINION_SIGNATURE_LABELS = [
    'DE GRIFFIER', 'DE VOORZITTER', 'DE SECRETARIS', 'DE AUDITEUR',
    'LE GREFFIER', 'LE PRÉSIDENT', 'LE PRESIDENT', 'LE SECRÉTAIRE', 'LE SECRETAIRE'
  ].freeze
  OPINION_BILINGUAL_ROLES = (OPINION_SIGNATURE_LABELS + ['DE EERSTE VOORZITTER', 'LE PREMIER PRÉSIDENT', 'LE PREMIER PRESIDENT']).freeze
  OPINION_COMPACT_LABELS = OPINION_SIGNATURE_LABELS.map { |label| label.delete(' ') }.freeze
  OPINION_PAIRED_OFFICES = {
    'LE GREFFIER' => %w[DEGRIFFIER], 'DE GRIFFIER' => %w[LEGREFFIER],
    'LE PRÉSIDENT' => %w[DEVOORZITTER], 'LE PRESIDENT' => %w[DEVOORZITTER], 'DE VOORZITTER' => %w[LEPRÉSIDENT LEPRESIDENT]
  }.freeze

  # A bilingual office may wrap before its final word. Only take undotted
  # signatures at the very end, never section titles followed by provisions.
  def jurisprudence_opinion_bilingual_signatures(lines, entries)
    previous_end = nil
    (entries.keys.min...lines.size).each do |i|
      line = lines[i].strip
      next unless line.match?(/\A(?:DE|LE) .+\s+[-–—]\s+(?:DE|LE)\b/)

      last = line.end_with?(',') ? i : i + 1
      label = lines[i..last].map(&:strip).join(' ')
      next unless label.end_with?(',')

      roles = label.delete_suffix(',').split(/\s+[-–—]\s+/, 2)
      next unless roles.map { |role| role.split.first }.sort == %w[DE LE]
      next unless roles.all? { |role| OPINION_BILINGUAL_ROLES.include?(role) }

      # A complete, comma-terminated label is already ordinary text. It
      # needs no new paragraph boundary unless two labels run together.
      # Only a wrapped first half can otherwise become a false heading.
      entries[i] = last if last > i || previous_end == i - 1
      previous_end = last
      names = ((last + 1)...lines.size).select { |j| lines[j].present? }
      next unless names.size.between?(1, 2) && names.all? { |j| lines[j].strip.match?(/\A\p{Lu}\.(?:-\p{Lu}\.)?\s+\p{Lu}[\p{Lu}’' ‐‑–-]+\.?\z/) }

      names.each { |j| entries[j] = j }
    end
  end

  def jurisprudence_opinion_signature_labels(lines, start, entries)
    previous_label = nil
    (start...lines.size).each do |i|
      line = lines[i].strip
      next if line.empty?

      # Some paired offices have spaces or an apostrophe inside the word.
      # Compare only the letters for the companion label, preserving the OCR.
      companion = previous_label && jurisprudence_companion_office?(previous_label, line)
      if companion || OPINION_SIGNATURE_LABELS.include?(line) || jurisprudence_damaged_signature_label?(lines, i, line)
        entries[i] = i
        previous_label = line
        next
      end

      # Some editions print both offices on one line. Only the next
      # signature belongs to them. Appended sections keep their headings.
      if line.match?(/\A(?:DE|LE) .+,\z/) && line.delete_suffix(',').split(/\s+[-–—]\s+/, 2).all? { |part| OPINION_SIGNATURE_LABELS.include?(part) }
        previous_label = line
        next
      end
      if previous_label && line.match?(/\A\p{Lu}\.\s+\p{Lu}[\p{Lu}’' .‐‑–-]+\.\z/)
        entries[i] = i
      elsif jurisprudence_heading_line?(line) || line.match?(JURISPRUDENCE_BLOCK_START)
        break
      end
      previous_label = nil
    end
  end

  def jurisprudence_companion_office?(previous_label, line)
    compact = line.delete_suffix(',').delete(" .'’")
    return true if OPINION_COMPACT_LABELS.include?(compact)

    translations = OPINION_PAIRED_OFFICES[previous_label]
    return false unless translations && line.match?(/\A[\p{Lu} ]+[.'’][\p{Lu} ]+,\z/)

    require 'did_you_mean/levenshtein'
    translations.any? { |label| DidYouMean::Levenshtein.distance(label, compact) == 1 }
  end

  # A dotted line or signature marker corroborates a single OCR error in an office
  # label. Only its styling changes. Never replace the source spelling.
  def jurisprudence_damaged_signature_label?(lines, index, line)
    return false unless line.match?(/\A(?:DE|LE) \p{Lu}{5,12}\z/)

    following = lines[(index + 1)..].find(&:present?)&.strip
    return false unless following&.match?(/\A(?:\.{3,}|…+)\z|\A\((?i:get\.|sign\.|s\.|signé)\)\s+\p{Lu}\./)

    require 'did_you_mean/levenshtein'
    OPINION_SIGNATURE_LABELS.any? { |label| DidYouMean::Levenshtein.distance(label, line) == 1 }
  end

  # A single run of isolated words in an otherwise structured caption is
  # not grounds for making the rest of the caption one paragraph. Join only
  # the run and its continuations, leaving names and uppercase labels alone.
  def jurisprudence_caption_lines(lines)
    return lines if lines.size < 3

    out = []
    i = 0
    while i < lines.size
      first = i
      i += 1 while i < lines.size && lines[i].match?(/\A[[:lower:]]+[,;]?\z/)
      if i == first
        out << lines[i]
        i += 1
        next
      end

      run = lines[first...i]
      left = out.last&.match?(/\s[[:lower:]]+\z/)
      right = lines[i]&.match?(/\A[[:lower:]]/)
      if run.size < 3 || !(left || right || run.any? { |s| JURISPRUDENCE_CONTINUATION_WORDS.include?(s) })
        out.concat(run)
        next
      end

      run.unshift(out.pop) if left
      if right
        run << lines[i]
        i += 1
      end
      out << run.join(' ')
    end
    out
  end

  # Look only within this block. A PDF may give every word of the opening
  # formula its own line, including "Le pourvoi en cassation est dirigé".
  def jurisprudence_recital_start?(lines, index, line, case_number)
    return true if line.match?(JURISPRUDENCE_RECITAL)
    return false if line.length > 64

    opening = lines[index, 6].take_while(&:present?)
    return false unless opening.size > 1 && opening.join.lstrip.match?(JURISPRUDENCE_RECITAL)
    return true unless case_number.to_s.start_with?('ARRCASS:')

    # Printed volumes can include a wrapped formula before the headnote.
    # Prefer the nearby court opening. A later ruling in the same volume
    # must not suppress a genuine opening hundreds of lines earlier.
    lines[index + 1, 120].none? { |following| following.match?(/\A[ \t]*(?:HET HOF|LA COUR)\b/) }
  end

  # Older reports and opinions can start directly with the reasoning. Check
  # for connected prose, never just the number of short lines. Party details,
  # signatures, tabular columns and lists keep their own line breaks.
  def jurisprudence_prose_start?(lines, index, line, party_block)
    block_start = index.zero? || lines[index - 1].strip.empty?
    return false unless line.match?(/\A(?:\d{1,3}(?:\.\d{1,3})*\.\s+)?[“«"(]?[[:upper:]]/) ||
                        (block_start && line.match?(/\A[[:lower:]]/))
    return false if line.match?(JURISPRUDENCE_PARTY_LABEL) || line.match?(JURISPRUDENCE_CAPTION_WORDS) ||
                    line.match?(/\t{2,}| {4,}/) || jurisprudence_heading_line?(line)
    return true if line.size > 240 && line.match?(/[[:lower:]]{3,}\.(?:\s|\z)/)

    # A paragraph can have no full stop until the very end. Look only at
    # its opening lines, outside party lists, and never past a blank line.
    if block_start && !party_block
      return true if line.size > 500 && line.count(' ') >= 50

      opening = lines[index, 12].map(&:strip).take_while do |s|
        !s.empty? && !s.match?(JURISPRUDENCE_CAPTION_WORDS) && !s.match?(JURISPRUDENCE_PARTY_LABEL) &&
          !s.match?(JURISPRUDENCE_BLOCK_START) && !s.match?(/\t{2,}| {4,}/)
      end
      return true if opening.count { |s| s.match?(/\A[[:lower:]]/) } >= 8 &&
                     opening.any? { |s| s.match?(/\s/) || JURISPRUDENCE_CONTINUATION_WORDS.include?(s) }
      # "De" / "Raad" / "voor" / "..." at the start of a sentence.
      # An institution printed as a party is not sufficient evidence.
      return true if opening.size >= 4 && JURISPRUDENCE_CONTINUATION_WORDS.include?(line.downcase) &&
                     opening[1].match?(/\A[[:upper:]][[:lower:]]+\z/) &&
                     JURISPRUDENCE_CONTINUATION_WORDS.include?(opening[2]) && opening[3].split.size >= 5
    end

    return false unless line.match?(/[[:lower:]]\z/) &&
                        (line.split.size >= 4 || JURISPRUDENCE_CONTINUATION_WORDS.include?(line.downcase))

    # A justified line may arrive one word per text box. A multi-word
    # continuation after that run distinguishes it from a column of labels.
    length = line.size
    singles = 0
    ((index + 1)...lines.size).each do |i|
      tail = lines[i].strip
      break unless tail.match?(/\A[[:lower:]]/) && !tail.match?(JURISPRUDENCE_BLOCK_START)
      break if tail.match?(JURISPRUDENCE_PARTY_LABEL) || tail.match?(JURISPRUDENCE_CAPTION_WORDS) || tail.match?(/\t{2,}| {4,}/)

      length += tail.size
      return true if tail.match?(/\s/) && (singles >= 3 || (i > index + 1 && length > 200))
      break unless tail.match?(/[[:lower:]]\z/)

      singles = tail.match?(/\s/) ? 0 : singles + 1
    end
    false
  end

  # Recover paragraph boundaries only at existing line ends. Some online
  # sources have one long paragraph per line, unlike a hard-wrapped PDF.
  def jurisprudence_paragraph_break?(previous, line, one_line_paragraphs, unsectioned)
    if unsectioned
      return true if line.match?(JURISPRUDENCE_CLAUSE_START)
      # Two consecutive paragraph-length source lines are not PDF wraps.
      # Preserve their boundary even in a long recital without punctuation.
      return true if previous.size > 500 && line.size > 500
      return true if previous.end_with?(';') && line.match?(/\A(?:[[:upper:]]|\d{1,2}\s)/)
    end
    return false unless previous.match?(JURISPRUDENCE_SENTENCE_END) && line.match?(/\A[“"‘'(«]?[[:upper:]]/)
    return true if one_line_paragraphs || previous.length > 240
    return false unless unsectioned

    # Keep initials, article numbers and abbreviations with the continuation.
    word = previous[/\b([[:upper:]]?[[:lower:]]{3,})[.!?]["”’»)\]]*\z/, 1]
    word && !JURISPRUDENCE_ABBREVIATIONS.include?(word.downcase)
  end

  # Whether the text of `following` continues the sentence `previous` ends:
  # never across a paragraph number, a list item or a heading; always after a
  # word no sentence ends with; otherwise only into a lowercase start when no
  # sentence ended (an initial or "art." ends none).
  def jurisprudence_continues?(previous, following)
    previous = previous.strip
    following = following.strip
    return false if previous.empty? || following.empty? || following.match?(JURISPRUDENCE_BLOCK_START)

    last = previous[/\S+\z/]
    return true if JURISPRUDENCE_CONTINUATION_WORDS.include?(last.downcase)
    return true if last.match?(%r{\A\d+(?:/\d+)*,\z}) && following.match?(%r{\A\d+(?:/\d+)*,})
    return false unless following.match?(/\A[“"‘'(«]?[[:lower:]]/)

    last.match?(/\A[[:upper:]]\.\z/) || last.match?(/\A(?:art|artt|nr|nrs|blz|cf|vgl|p|pp)\.\z/i) ||
      !previous.match?(JURISPRUDENCE_SENTENCE_END)
  end

  # The confirmed entries of every run of legend entries with
  # PARTY_LEGEND_MIN_ENTRIES of them or more go; every other line, an
  # unconfirmed entry inside the run too, stays in place.
  def strip_party_legend(lines)
    kept = []
    i = 0
    while i < lines.length
      entries = []
      j = i
      while j < lines.length && (size = party_legend_entry(lines, j)).positive?
        entries << [j, size, party_legend_confirmed?(*party_legend_parts(lines, j, size))]
        j += size
      end
      if entries.count { |_, _, confirmed| confirmed } >= PARTY_LEGEND_MIN_ENTRIES
        entries.each { |start, length, confirmed| kept.concat(lines[start, length]) unless confirmed }
        i = j
        next
      end
      kept << lines[i]
      i += 1
    end
    kept
  end

  # The abbreviation and the name of the legend entry of `size` lines starting
  # at lines[index].
  def party_legend_parts(lines, index, size)
    first = lines[index].strip
    return first.split(':', 2).map(&:strip) if size == 1

    [first.delete_suffix(':').strip, lines[index + size - 1].strip]
  end

  # Whether the entry names a party of PARTY_LEGEND_NAMES with that party's own
  # name, whole or cut by the clip.
  def party_legend_confirmed?(abbreviation, name)
    name = ParliamentaryHelper.party_key(name)
    PARTY_LEGEND_NAMES.fetch(ParliamentaryHelper.party_key(abbreviation), []).any? do |full|
      name == full || (name.length >= PARTY_LEGEND_CLIPPED_NAME_MIN && full.start_with?(name))
    end
  end

  # How many lines the legend entry starting at lines[index] takes (0: none).
  def party_legend_entry(lines, index)
    first = lines[index].strip
    return 0 if first.length > 80

    name_at = ->(k) { k < lines.length && lines[k].strip.length.between?(2, 80) && !lines[k].include?(':') }
    return 3 if first.length <= 20 && first.match?(PARTY_LEGEND_ABBREVIATION) && lines[index + 1]&.strip == ':' && name_at.call(index + 2)
    return 2 if first.length <= 22 && first.match?(PARTY_LEGEND_ABBREVIATION_COLON) && name_at.call(index + 1)
    return 1 if first.match?(PARTY_LEGEND_ONE_LINE) && first.split(':', 2).first.strip.length <= 20

    0
  end

  # Check if a line is a bilingual header (contains both NL and FR text)
  def bilingual_header?(line)
    BILINGUAL_HEADER_PATTERNS.any? { |pat| line.match?(pat) }
  end

  # Check if a line is a common PDF header that should be skipped
  def skip_header_line?(line)
    downcased = line.downcase

    # Parliament names (bilingual)
    return true if downcased.match?(/\Achambre des repr[ée]sentants(?: de belgique)?\z/)
    return true if downcased == 'belgische kamer van volksvertegenwoordigers'

    # Document reference headers - very specific patterns
    return true if line.match?(/^DOC\s+\d+$/i)

    # Letter-spaced headers (any 5+ single letters separated by spaces)
    return true if line.match?(/^([A-Z]\s+){4,}[A-Z]?/i)

    # OCR spacing has already been collapsed. A session number or the word
    # législature can be part of a speech or the official cover title.
    return true if line.match?(/\ACHAMBRE\s+(?:[·•]\s*)?\d+\s*(?:ère|re|e)?\s*SESSION\s+DE\s+LA\s+\d+\s*(?:ère|re|e)?\s*L[ÉE]GISLATURE(?:\s+[\d–-]+)*\z/i)
    return true if line.match?(/\AKAMER\s+(?:[·•]\s*)?\d+\s*(?:ste|de|e)?\s*ZITTING\s+VAN\s+DE\s+\d+\s*(?:ste|de|e)?\s*ZITTINGSPERIODE(?:\s+[\d–-]+)*\z/i)

    # The same running footers as the extraction really leaves them, with blanks inside and between the words:
    # "2 e  SESSION  DELA  52e  LÉGISLATURE", "K AMER    4e  Z ITTING VAN DE 53e Z ITTING SPE RIO DE". The two patterns
    # above expect clean spacing, so these lines came back into the text: 1,825 of them in 147 of 338 sampled Chamber
    # and Senate documents, and the Dutch one, which ends in " DE", ran on into the heading under it. The whole line
    # has to be the footer, and in capitals: a session named in a speech stays, and so does the lower-case session
    # line of a Walloon cover ("4e session de la XIIe législature").
    compact = line.gsub(/[[:space:]]+/, '')
    return true if compact.match?(CHAMBER_PAGE_FOOTER)

    # The colophon line. The former rule for the Chamber's name took it, with every sentence that named the Chamber.
    return true if compact.unicode_normalize(:nfkc).casecmp?(CHAMBER_COLOPHON)

    false
  end

  # A page footer of the Chamber without its blanks, once or in both languages: an optional "CHAMBRE" or "KAMER",
  # the session, the legislature and the years. The second French form is the same footer set in small capitals, as
  # one extraction leaves it ("4 e  session  dela  52e  lÉgislature").
  CHAMBER_PAGE_FOOTER = /
    \A(?:
      (?:(?:CHAMBRE|KAMER)[·•]?)?
      \d+(?i:ère|re|ste|de|e)?
      (?:SESSIONDELA\d+(?i:ère|re|e)?L[ÉE]GISLATURE|sessiondela\d+elÉgislature|ZITTINGVANDE\d+(?i:ste|de|e)?ZITTINGSPERIODE)
      [\d–-]*
    ){1,2}\z
  /x
  CHAMBER_COLOPHON = 'Publicationsofficielleséditéesparlachambredesreprésentants'

  # Skip running document headers that repeat on every page
  # e.g. "DOC 52 0046/001" with page content
  def skip_running_doc_header?(line)
    # "DOC 52 0046/001" or "DOC 55 1234/005" with optional trailing content
    return true if line.match?(%r{\ADOC\s+\d{2,3}\s+\d{3,5}/\d{1,3}\s*\z}i)

    # "KAMER · 5e ZITTING VAN DE 55e ZITTINGSPERIODE" type running headers
    return true if line.match?(/\AKAMER\s*·/i)
    return true if line.match?(/\ACHAMBRE\s*·/i)

    # Recycled paper notice
    return true if line.match?(/gerecycleerd\s+papier/i)
    return true if line.match?(/papier\s+recycl[ée]/i)

    # "Imprimé par le Service" / "Gedrukt door de Dienst" (printing notice)
    return true if line.match?(/\A(?:Imprim|Gedrukt)\s+(?:par|door)/i)

    false
  end

  # Skip metadata noise lines
  def skip_metadata_line?(line)
    # Standalone page numbers
    return true if line.match?(/^\d{1,3}$/)
    # Standalone document numbers
    return true if line.match?(%r{^\d+/\d+$})
    # Standalone years
    return true if line.match?(/^(19|20)\d{2}$/)
    # OCR garbage
    return true if line.match?(/^Cn:\s*°\s*Tek\s+aangenomen/i)
    return true if line.match?(/^oor:\s+Wetsontwe?r?\.?\s*$/i)
    # Doc ss metadata prefix lines (standalone)
    return true if line.match?(%r{\A(?:Doc\s*s{0,2}|poc\s*s?\d?)\s+\d{1,5}/\d{1,5}\s*\z}i)
    # "Zie." / "Voir." standalone references
    return true if line.match?(/\A(?:Zie|Voir)\.\s*\z/i)
    # "021100:" type reference codes
    return true if line.match?(/\A\d{6}:\s/)

    false
  end
end
