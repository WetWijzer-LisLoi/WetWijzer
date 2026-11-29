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

    module_function

    def court(value)
      case value
      when 'privacy_authority'
        return ["(cases.case_number GLOB 'ECLI:BE:GBAPD:*' OR cases.case_number GLOB 'ECLI:BE:COPRIV:*')", []]
      when 'raad_van_state'
        return ["(cases.case_number GLOB 'RVSADV:*' OR cases.case_number GLOB 'ECLI:BE:RVSCE:*' " \
                "OR court LIKE '%Raad van State%' OR court LIKE '%Conseil d%tat%')", []]
      end

      key = COURTS[value]
      return contains_any('court', [value]) unless key

      contains_any('court', court_names(key))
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
    private_class_method :contains_any
  end
end
