# frozen_string_literal: true

module Search
  module JurisprudenceFilters
    COURTS = {
      'grondwettelijk_hof' => :grondwettelijk_hof, 'cassatie' => :hof_van_cassatie,
      'raad_van_state' => :raad_van_state, 'beroep' => :hof_van_beroep,
      'arbeidshof' => :arbeidshof, 'hof_van_assisen' => :hof_van_assisen,
      'arbeidsrechtbank' => :arbeidsrechtbank, 'eerste_aanleg' => :rechtbank_eerste_aanleg,
      'ondernemingsrechtbank' => :ondernemingsrechtbank,
      'vredegerecht' => :vredegerecht, 'politierechtbank' => :politierechtbank
    }.freeze
    # The Dutch and French corpus labels, including older names and punctuation.
    OTHER_COURT_NAMES = {
      grondwettelijk_hof: ['Arbitragehof', "Cour d'arbitrage", 'Cour d’arbitrage'],
      hof_van_beroep: ['Cour d’appel'],
      hof_van_assisen: ['Cour d’assises'],
      ondernemingsrechtbank: ['Tribunal de l’entreprise', 'Rechtbank van koophandel', 'Handelsrechtbank', 'Tribunal de commerce'],
      # Production also files a few judgments under their ECLI court code alone (Sol 2026-11-29 06:47:47Z): PIBRL and
      # PILUX among the courts of first instance, TTBRL among the labour tribunals, as scripts/judges/extract_judges.py
      # groups them and as their texts name them (2026-11-29: 20 of PIBRL's 22 rows name the first instance, PILUX's one
      # row too, TTBRL's one row the labour tribunal). No other bare code is a production label.
      rechtbank_eerste_aanleg: ['Rechtbank eerste aanleg', 'Tribunal de premiere instance', 'PIBRL', 'PILUX'],
      arbeidsrechtbank: ['TTBRL']
    }.freeze
    # The first name supplies the translated label for the advanced search form.
    SUBJECTS = {
      'civil' => ['Burgerlijk recht', 'Droit civil', 'burgerlijk_recht'],
      'criminal' => ['Strafrecht', 'Droit pénal'],
      'labour' => ['Arbeidsrecht', 'Droit du travail'],
      'tax' => ['Fiscaal recht', 'Belastingrecht', 'Droit fiscal', 'fiscaal_recht'],
      'administrative' => ['Bestuursrecht', 'Droit administratif'],
      'commercial' => ['Handelsrecht', 'Droit commercial'],
      'constitutional' => ['Grondwettelijk recht', 'Constitutioneel recht', 'Droit constitutionnel'],
      'social' => ['Sociaal recht', 'Droit social', 'sociaal_recht'],
      'company' => ['Vennootschapsrecht', 'Droit des sociétés']
    }.freeze
    # The dedicated jurisprudence page submits these established Dutch keys, one for each subject above.
    SUBJECT_KEYS = {
      'burgerlijk_recht' => 'civil', 'strafrecht' => 'criminal', 'arbeidsrecht' => 'labour',
      'fiscaal_recht' => 'tax', 'bestuursrecht' => 'administrative', 'grondwettelijk' => 'constitutional',
      'sociaal_recht' => 'social', 'vennootschapsrecht' => 'company', 'handelsrecht' => 'commercial'
    }.freeze

    # A court holding at most this many cases is selected by its exact corpus labels, read through idx_court, so its
    # count and its page read its own cases only. A larger one keeps its LIKE condition: SQLite then walks idx_date,
    # newest first, until a page is full, and counts by reading the whole table. On production on 2026-11-29 (323,061
    # cases under 60 labels), first runs of the first page, the exact labels before the LIKE condition: the courts of
    # first instance (1,409 cases) 0.509 s through idx_court against 19.191 s through idx_date, the labour tribunals
    # (2,771) 1.297 s against 0.030 s, the Constitutional Court (4,908) 7.061 s against 0.011 s and the labour courts
    # (8,723) 5.351 s against 0.008 s. The commercial courts (395 cases) are below the limit too. A cold first /laws
    # render of the raw PIBRL (22 cases) took 46.3 s and showed no case-law section, past the 8-second source limit;
    # through its one label the whole search took 0.050 s.
    EXACT_LABEL_LIMIT = 3_000
    # The corpus labels with their case counts, from idx_court alone: on production 60 labels in 0.064 s, 0.655 s
    # before the index was in memory. The court's names are compared with the counted labels, not with each case.
    LABEL_COUNTS_SQL = 'WITH labels AS MATERIALIZED (SELECT court AS label, COUNT(*) AS n FROM cases INDEXED BY idx_court ' \
                       'GROUP BY court) SELECT label, n FROM labels WHERE '

    module_function

    # The condition of a court filter value, with its bound values. Given the corpus, a court of at most
    # EXACT_LABEL_LIMIT cases becomes the exact labels its names select, the same cases as the LIKE condition.
    def court(value, db: nil)
      case value
      when 'privacy_authority'
        return ["(cases.case_number GLOB 'ECLI:BE:GBAPD:*' OR cases.case_number GLOB 'ECLI:BE:COPRIV:*')", []]
      when 'competition_authority'
        # The Competition Authority's file, its predecessor's decisions included (open item 67): keys BMA:<id>.
        return ["cases.case_number GLOB 'BMA:*'", []]
      when 'financial_authority'
        # FSMA's settlements and sanctions, its predecessor's included (open item 67): keys FSMA:<file name>.
        return ["cases.case_number GLOB 'FSMA:*'", []]
      when 'flemish_administrative_courts'
        # The five courts of the DBRC (open item 67): keys <court>:<decision number>, the RvVb's above all.
        return ["(cases.case_number GLOB 'RVVB:*' OR cases.case_number GLOB 'MHHC:*' OR cases.case_number GLOB 'HHC:*' " \
                "OR cases.case_number GLOB 'RVERKB:*' OR cases.case_number GLOB 'RSTVB:*')", []]
      when 'raad_van_state'
        return ["(cases.case_number GLOB 'RVSADV:*' OR cases.case_number GLOB 'ECLI:BE:RVSCE:*' " \
                "OR court LIKE '%Raad van State%' OR court LIKE '%Conseil d%tat%')", []]
      end

      # A DBRC court by its own Dutch or French name exactly: "Handhavingscollege" is also the end of its
      # predecessor's name (Astra 2026-12-14 20:19:53Z).
      dbrc = dbrc_names(value)
      return ["cases.court IN (#{Array.new(dbrc.size, '?').join(', ')})", dbrc] if dbrc

      key = COURTS[value]
      names = key ? court_names(key) : [value]
      exact_label_condition(db, names) || contains_any('court', names)
    end

    # `cases.court IN (...)` over the labels the LIKE condition of names selects, compared by SQLite itself, or `0 = 1`
    # when no label matches. nil without a corpus, above EXACT_LABEL_LIMIT cases, or on a corpus without idx_court.
    def exact_label_condition(db, names)
      return unless db

      condition, patterns = contains_any('label', names)
      rows = db.execute(LABEL_COUNTS_SQL + condition, patterns)
      return if rows.sum { |row| row[1].to_i } > EXACT_LABEL_LIMIT
      return ['0 = 1', []] if rows.empty?

      ["cases.court IN (#{Array.new(rows.size, '?').join(', ')})", rows.map(&:first)]
    rescue SQLite3::Exception
      nil
    end

    # The Dutch and French names of the DBRC court a value names, trimmed and case-folded, or nil.
    def dbrc_names(value)
      folded = value.to_s.strip.downcase
      JurisprudenceReferenceHelper::DBRC_FRENCH.find { |dutch, french| [dutch, french].any? { |name| name.downcase == folded } }
    end

    # A court's Dutch and French names with its older names and punctuation variants, as the corpus writes them. The
    # advanced search and the dedicated case-law page both match a court by these (Sol 2026-11-28 15:52:50Z).
    def court_names(key)
      BelgianCourtService.court_info(key).values_at(:name_nl, :name_fr) + OTHER_COURT_NAMES.fetch(key, [])
    end

    # The LIKE patterns of those names, for a column compared with ESCAPE '\'.
    def court_patterns(key)
      like_patterns(court_names(key))
    end

    # The key of the first court whose names a corpus court label contains, in the order given; nil when none does.
    # Unicode case folding, so "COUR D’ASSISES DE LIÈGE" is a court of assize.
    def court_key_for(label, keys)
      text = label.to_s.downcase
      keys.find { |key| court_names(key).any? { |name| text.include?(name.downcase) } }
    end

    def subject(value)
      key = SUBJECT_KEYS.fetch(value, value)
      names = SUBJECTS[key]
      return contains_any('subject_matter', [value]) unless names

      # Juportal also stores composites such as 'Overige - Strafrecht'.
      # Keep the old English keys and match whole categories inside composites.
      contains_any("(' - ' || subject_matter || ' - ')", (names + [key, value]).uniq.map { |name| " - #{name} - " })
    end

    def contains_any(column, names)
      values = like_patterns(names)
      clauses = values.map { "#{column} LIKE ? ESCAPE '\\'" }
      ["(#{clauses.join(' OR ')})", values]
    end

    # The LIKE patterns (with ESCAPE '\') of names as the corpus may write them.
    def like_patterns(names)
      # SQLite LIKE folds ASCII capitals only; Juportal also prints some labels entirely in capitals.
      names.flat_map { |name| name.ascii_only? ? [name] : [name, name.upcase] }.uniq
           .map { |name| "%#{ActiveRecord::Base.sanitize_sql_like(name)}%" }
    end
    private_class_method :contains_any, :exact_label_condition
  end
end
