# frozen_string_literal: true

# == Bookmark
#
# Server-side bookmark storage for laws. Replaces localStorage-based bookmarks.
# Contains public law metadata only (NUMAC, title) - no encryption needed.
# Requires user account.
#
# Columns:
#   user_id      - Owner
#   numac        - Belgian Official Gazette number (unique per user)
#   title        - Law title (display purposes)
#   url          - Full URL to the law page
#   folder       - Optional folder for organization
#   bookmarked_at - When the bookmark was created
class Bookmark < AccountRecord
  belongs_to :user

  # The keys a bookmark can have: a legislation or FiscoNet NUMAC, or, from the bookmark buttons of the search results
  # (since 17f442254, 2026-10-24), juris:<case id> for a judgment or an advisory opinion and parl:<document id> for a
  # parliamentary document. Sol 2026-11-28 13:23:39Z: the check, the import and the bookmarks page accept the prefixed
  # keys only in this exact shape, and open them at their own source's page.
  KEY_FORMAT = /\A(?:[0-9A-Za-z_-]{1,50}|(?:juris|parl):[1-9][0-9]{0,17})\z/
  SOURCE_KEY = /\A(juris|parl):([1-9][0-9]{0,17})\z/

  # [:jurisprudence, case id], [:parliamentary, document id], or [:legislation, nil] for every other key.
  def self.source(key)
    match = SOURCE_KEY.match(key.to_s)
    return [:legislation, nil] unless match

    [match[1] == 'juris' ? :jurisprudence : :parliamentary, Integer(match[2], 10)]
  end

  validates :numac, presence: true,
                    length: { maximum: 50 },
                    uniqueness: { scope: :user_id, message: 'already bookmarked' }
  validates :title, length: { maximum: 500 }
  validates :url, length: { maximum: 1000 }
  validates :folder, length: { maximum: 100 }

  scope :recent, -> { order(bookmarked_at: :desc) }
  scope :by_folder, ->(folder) { where(folder: folder) if folder.present? }
  scope :uncategorized, -> { where(folder: [nil, '']) }

  def self.folders_for_user(user)
    where(user: user).where.not(folder: [nil, '']).distinct.pluck(:folder).sort
  end
end
