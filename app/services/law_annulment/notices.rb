# frozen_string_literal: true

module LawAnnulment
  # The Belgian Official Gazette's notices of an annulment by the Council of State, each with the act it concerns: a
  # reviewed table, not a rule run when a page is requested (Sol 2026-11-30: 56 records titled only with the annulment;
  # Sol 2026-12-01 07:37:41Z: the review of the pairs).
  #
  # Before 1984 a NUMAC begins with the act's date. Each of the first 31 notices has exactly one record of that date
  # whose subject matches its own, published 414 days or more before it; the candidates 1983021502 and 1983021503, both
  # published on 28 August 1984, are left out. 1949062517 is paired by its act's own French note ("voir M.B. du
  # 11-05-1950"), 278 days after the act. The dates are the publication dates of the Justel headers, the same day in
  # Dutch and French (read 2026-12-01; test/fixtures/files/annulment_notices_1136.json). 1967122226 concerns one
  # article, which its heading names: "( Artikel I )", "( Article 1er)".
  #
  # A notice says that an annulment was published; WetWijzer holds no text of these notices beyond their heading, so it
  # does not show how far the annulment reaches. The act's legal status (LawAnnulment, its repeal, its own notes) stays
  # apart from the notice.
  module Notices
    Pair = Data.define(:notice, :act, :notice_published, :act_published, :article) do
      # The article the notice's heading names, in the language of the text (1 Dutch, 2 French), or nil.
      def article_in(language_id) = article&.fetch(language_id == 1 ? 1 : 2)
    end

    def self.pair(notice, act, notice_published, act_published, article: nil)
      Pair.new(notice: notice, act: act, notice_published: Date.iso8601(notice_published),
               act_published: Date.iso8601(act_published), article: article&.freeze)
    end

    PAIRS = [
      pair('1949021903', '1949021907', '1950-06-10', '1949-03-09'),
      pair('1950021501', '1950021505', '1951-06-28', '1950-04-05'),
      pair('1950041103', '1950041101', '1951-06-10', '1950-04-22'),
      pair('1961102401', '1961102403', '1965-01-28', '1961-11-02'),
      pair('1964040901', '1964040905', '1966-04-07', '1964-04-23'),
      pair('1964103001', '1964103002', '1966-05-06', '1964-11-04'),
      pair('1965030501', '1965030502', '1966-09-03', '1965-03-09'),
      pair('1965031001', '1965031004', '1968-02-21', '1965-03-17'),
      pair('1967070551', '1967070509', '1974-05-23', '1967-08-19'),
      pair('1967111301', '1967111306', '1970-03-06', '1967-11-17'),
      pair('1967122226', '1967122223', '1974-04-26', '1967-12-30', article: { 1 => 'Artikel I', 2 => 'Article 1er' }),
      pair('1970020905', '1970020901', '1974-03-12', '1970-02-14'),
      pair('1971041913', '1971041917', '1974-07-27', '1971-05-04'),
      pair('1971062409', '1971062401', '1976-01-10', '1971-06-29'),
      pair('1971100415', '1971100403', '1974-05-22', '1971-10-07'),
      pair('1971102112', '1971102102', '1975-09-26', '1972-02-08'),
      pair('1972022402', '1972022403', '1974-07-27', '1972-02-29'),
      pair('1972060602', '1972060601', '1974-02-07', '1972-06-07'),
      pair('1972102405', '1972102403', '1975-10-31', '1972-11-14'),
      pair('1973051008', '1973051003', '1976-10-19', '1973-05-24'),
      pair('1973071201', '1973071205', '1976-01-20', '1973-08-09'),
      pair('1973083050', '1973083002', '1976-04-09', '1973-09-25'),
      pair('1973091701', '1973091702', '1976-04-06', '1973-09-25'),
      pair('1973092710', '1973092708', '1975-05-30', '1973-12-07'),
      pair('1974022806', '1974022801', '1976-07-06', '1974-03-01'),
      pair('1974032705', '1974032707', '1976-06-10', '1974-04-12'),
      pair('1974080124', '1974080103', '1976-06-12', '1974-08-27'),
      pair('1975020102', '1975020103', '1978-03-23', '1975-03-01'),
      pair('1977041906', '1977041901', '1984-07-06', '1977-05-24'),
      pair('1977120520', '1977120519', '1984-04-20', '1977-12-31'),
      pair('1980060905', '1980060901', '1984-07-13', '1980-06-18'),
      pair('1949062517', '1949062515', '1950-05-11', '1949-08-06')
    ].freeze
    BY_NOTICE = PAIRS.index_by(&:notice).freeze
    BY_ACT = PAIRS.index_by(&:act).freeze

    # The pair whose notice is this NUMAC, or nil.
    def self.for_notice(numac) = BY_NOTICE[numac.to_s]

    # The pair whose act is this NUMAC, or nil.
    def self.for_act(numac) = BY_ACT[numac.to_s]
  end
end
