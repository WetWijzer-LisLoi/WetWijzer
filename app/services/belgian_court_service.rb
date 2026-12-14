# frozen_string_literal: true

# Service providing structured metadata about Belgian courts
# Based on Belgian Constitution, Judicial Code (Gerechtelijk Wetboek)
#
# Court hierarchy:
#   Level 1: Supreme Courts (Hoogste rechtscolleges)
#   Level 2: Appeal Courts (Hoven)
#   Level 3: First Instance Courts (Rechtbanken)
#   Level 4: Minor Courts (Lagere rechtbanken)
# The case-law filter lists the administrative jurisdictions below the Council of State, such as the
# Handhavingscollege, in a group of their own (5, Administratieve rechtscolleges).
class BelgianCourtService
  # Court categories
  CATEGORIES = {
    judicial: 'judicial',
    administrative: 'administrative',
    constitutional: 'constitutional'
  }.freeze

  # Court metadata with hierarchy, names, and appeal routes
  COURTS = {
    # Level 1: Supreme Courts
    hof_van_cassatie: {
      level: 1,
      category: :judicial,
      name_nl: 'Hof van Cassatie',
      name_fr: 'Cour de cassation',
      appeal_to: nil,
      appeal_deadline_days: nil,
      description_nl: 'Hoogste rechterlijke instantie, toetst alleen rechtsvragen',
      description_fr: 'Cour suprême judiciaire, examine uniquement les questions de droit'
    },
    grondwettelijk_hof: {
      level: 1,
      category: :constitutional,
      name_nl: 'Grondwettelijk Hof',
      name_fr: 'Cour constitutionnelle',
      appeal_to: nil,
      appeal_deadline_days: nil,
      description_nl: 'Toetst grondwettigheid van wetten, decreten en ordonnanties',
      description_fr: 'Contrôle la constitutionnalité des lois, décrets et ordonnances'
    },
    raad_van_state: {
      level: 1,
      category: :administrative,
      name_nl: 'Raad van State',
      name_fr: "Conseil d'État",
      appeal_to: nil,
      appeal_deadline_days: nil,
      description_nl: 'Hoogste administratieve rechtscollege en adviesorgaan',
      description_fr: 'Cour administrative suprême et organe consultatif'
    },

    # Level 2: Appeal Courts
    hof_van_beroep: {
      level: 2,
      category: :judicial,
      name_nl: 'Hof van beroep',
      name_fr: "Cour d'appel",
      appeal_to: :hof_van_cassatie,
      appeal_deadline_days: 90,
      description_nl: 'Behandelt hoger beroep van rechtbanken eerste aanleg',
      description_fr: 'Traite les appels des tribunaux de première instance'
    },
    arbeidshof: {
      level: 2,
      category: :judicial,
      name_nl: 'Arbeidshof',
      name_fr: 'Cour du travail',
      appeal_to: :hof_van_cassatie,
      appeal_deadline_days: 90,
      description_nl: 'Behandelt hoger beroep van arbeidsrechtbanken',
      description_fr: 'Traite les appels des tribunaux du travail'
    },
    hof_van_assisen: {
      level: 2,
      category: :judicial,
      name_nl: 'Hof van assisen',
      name_fr: "Cour d'assises",
      appeal_to: :hof_van_cassatie,
      appeal_deadline_days: 15,
      description_nl: 'Berecht zwaarste misdrijven met jury',
      description_fr: 'Juge les crimes les plus graves avec jury'
    },

    # Level 3: First Instance Courts
    rechtbank_eerste_aanleg: {
      level: 3,
      category: :judicial,
      name_nl: 'Rechtbank van eerste aanleg',
      name_fr: 'Tribunal de première instance',
      appeal_to: :hof_van_beroep,
      appeal_deadline_days: 30,
      description_nl: 'Algemene burgerlijke en strafrechtelijke bevoegdheid',
      description_fr: 'Compétence générale civile et pénale'
    },
    arbeidsrechtbank: {
      level: 3,
      category: :judicial,
      name_nl: 'Arbeidsrechtbank',
      name_fr: 'Tribunal du travail',
      appeal_to: :arbeidshof,
      appeal_deadline_days: 30,
      description_nl: 'Arbeidsgeschillen en sociale zekerheid',
      description_fr: 'Litiges du travail et sécurité sociale'
    },
    ondernemingsrechtbank: {
      level: 3,
      category: :judicial,
      name_nl: 'Ondernemingsrechtbank',
      name_fr: "Tribunal de l'entreprise",
      appeal_to: :hof_van_beroep,
      appeal_deadline_days: 30,
      description_nl: 'Handelsgeschillen, faillissementen, vennootschapsrecht',
      description_fr: 'Litiges commerciaux, faillites, droit des sociétés'
    },

    # Level 4: Minor Courts
    vredegerecht: {
      level: 4,
      category: :judicial,
      name_nl: 'Vredegerecht',
      name_fr: 'Justice de paix',
      appeal_to: :rechtbank_eerste_aanleg,
      appeal_deadline_days: 30,
      description_nl: 'Burgerlijke geschillen ≤ €5.000, huur, bewind',
      description_fr: 'Litiges civils ≤ 5.000 €, bail, administration'
    },
    politierechtbank: {
      level: 4,
      category: :judicial,
      name_nl: 'Politierechtbank',
      name_fr: 'Tribunal de police',
      appeal_to: :rechtbank_eerste_aanleg,
      appeal_deadline_days: 30,
      description_nl: 'Verkeersovertredingen, overtredingen',
      description_fr: 'Infractions routières, contraventions'
    },

    # Special courts
    beslagrechter: {
      level: 3,
      category: :judicial,
      name_nl: 'Beslagrechter',
      name_fr: 'Juge des saisies',
      appeal_to: :hof_van_beroep,
      appeal_deadline_days: 30,
      description_nl: 'Beslag- en executiegeschillen',
      description_fr: 'Saisies et litiges d\'exécution'
    },
    handhavingscollege: {
      level: 2,
      category: :administrative,
      name_nl: 'Handhavingscollege',
      name_fr: 'Collège de maintien',
      appeal_to: :raad_van_state,
      appeal_deadline_days: 60,
      description_nl: 'Vlaamse administratieve handhaving',
      description_fr: 'Exécution administrative flamande'
    },
    # The DBRC's other courts (decree of 4 April 2014, 2014035564, art. 2; the former environmental college as the
    # French acts name it). No appeal route is given: none has been checked for them.
    milieuhandhavingscollege: {
      level: 2,
      category: :administrative,
      name_nl: 'Milieuhandhavingscollege',
      name_fr: 'Collège de maintien environnemental',
      appeal_to: nil,
      appeal_deadline_days: nil,
      description_nl: 'Vlaamse milieuhandhaving, voorganger van het Handhavingscollege',
      description_fr: 'Maintien environnemental flamand, prédécesseur du Collège de maintien'
    },
    raad_voor_vergunningsbetwistingen: {
      level: 2,
      category: :administrative,
      name_nl: 'Raad voor Vergunningsbetwistingen',
      name_fr: 'Conseil pour les Contestations des Autorisations',
      appeal_to: nil,
      appeal_deadline_days: nil,
      description_nl: 'Beroepen tegen vergunningsbeslissingen in Vlaanderen',
      description_fr: "Recours contre les décisions d'autorisation en Flandre"
    },
    raad_voor_verkiezingsbetwistingen: {
      level: 2,
      category: :administrative,
      name_nl: 'Raad voor Verkiezingsbetwistingen',
      name_fr: 'Conseil des Contestations électorales',
      appeal_to: nil,
      appeal_deadline_days: nil,
      description_nl: 'Betwistingen over lokale en provinciale verkiezingen in Vlaanderen',
      description_fr: 'Contestations des élections locales et provinciales en Flandre'
    },
    raad_studievoortgangsbeslissingen: {
      level: 2,
      category: :administrative,
      name_nl: 'Raad voor betwistingen inzake studievoortgangsbeslissingen',
      name_fr: 'Conseil de règlement des différends en matière de décisions sur la progression des études',
      appeal_to: nil,
      appeal_deadline_days: nil,
      description_nl: 'Betwistingen over studievoortgangsbeslissingen in het Vlaamse hoger onderwijs',
      description_fr: "Différends sur les décisions de progression des études dans l'enseignement supérieur flamand"
    }
  }.freeze

  # The captions of the case-law filter's court groups, in each site's language and in sentence case, naming their
  # members (Sol 2026-11-28 15:17:47Z and 15:52:50Z; the German and English sites had "Level 1" to "Level 4").
  LEVEL_LABELS = {
    1 => { nl: 'Hoogste rechtscolleges', fr: 'Cours suprêmes', de: 'Oberste Gerichte und Staatsrat',
           en: 'Highest courts and Council of State' },
    2 => { nl: 'Hoven', fr: "Cours d'appel, du travail et d'assises", de: 'Appellations- und Assisenhöfe', en: 'Appeal and assize courts' },
    3 => { nl: 'Rechtbanken', fr: 'Tribunaux', de: 'Gerichte erster Instanz und Fachgerichte',
           en: 'First-instance and specialist courts' },
    4 => { nl: 'Lagere rechtbanken', fr: 'Juridictions inférieures', de: 'Friedensgerichte und Polizeigerichte',
           en: 'Justices of the peace and police courts' },
    5 => { nl: 'Administratieve rechtscolleges', fr: 'Juridictions administratives', de: 'Verwaltungsgerichte',
           en: 'Administrative jurisdictions' }
  }.freeze
  ADMINISTRATIVE_GROUP = 5

  class << self
    # Get court info by key
    def court_info(court_key)
      COURTS[court_key.to_sym]
    end

    # Get court name in specified locale
    def court_name(court_key, locale = :nl)
      info = court_info(court_key)
      return nil unless info

      locale == :nl ? info[:name_nl] : info[:name_fr]
    end

    # The caption of a court group in the site's language; the French one for any other locale.
    def level_label(level, locale = :nl)
      LEVEL_LABELS.dig(level, locale.to_sym) || LEVEL_LABELS.dig(level, :fr) || "Level #{level}"
    end

    # The group a court is listed under in the case-law filter: its level, or the administrative jurisdictions for an
    # administrative one below the Council of State (Sol 2026-11-28 15:52:50Z: the Handhavingscollege is no court of
    # appeal).
    def selector_level(court_key)
      info = court_info(court_key)
      return nil unless info

      info[:category] == :administrative && info[:level] > 1 ? ADMINISTRATIVE_GROUP : info[:level]
    end
  end
end
