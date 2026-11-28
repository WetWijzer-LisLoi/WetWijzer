// The bookmarks page's view of the server's records (Sol 2026-11-28 14:44:14Z). GET /api/bookmarks names a row's time
// bookmarked_at and its folders as plain names, where the page read created_at or addedAt and folder objects, so after
// a reload no date or folder showed; an import goes out as new rows only, in batches the server accepts.

export function normalizeBookmark(row) {
  return {
    numac: row.numac,
    title: row.title || row.numac,
    addedAt: row.bookmarked_at || row.created_at || row.addedAt,
    folder: row.folder || undefined,
    url: row.url,
    kind: row.kind,
    path: row.path,
    reference: row.reference
  }
}

// Plain names (the API) or folder objects (an export, the page's own new folders), each name once.
export function normalizeFolders(list) {
  const seen = new Set()
  return (Array.isArray(list) ? list : []).flatMap((folder) => {
    const name = typeof folder === 'string' ? folder : typeof folder?.name === 'string' ? folder.name : ''
    if (!name || seen.has(name)) return []
    seen.add(name)
    return [{ name, createdAt: typeof folder?.createdAt === 'string' ? folder.createdAt : undefined }]
  })
}

// POST /api/bookmarks/import takes at most 1000 rows and 256 KB in one request (Api::BookmarksController::IMPORT_LIMIT,
// IMPORT_MAX_BYTES); each batch stays well below both.
export const IMPORT_BATCH_ROWS = 200
export const IMPORT_BATCH_BYTES = 128 * 1024

export function importBatches(rows, { maxRows = IMPORT_BATCH_ROWS, maxBytes = IMPORT_BATCH_BYTES } = {}) {
  const encoder = new TextEncoder()
  const batches = []
  let batch = []
  let bytes = 0
  for (const row of rows) {
    const size = encoder.encode(JSON.stringify(row)).length + 1
    if (batch.length && (batch.length >= maxRows || bytes + size > maxBytes)) {
      batches.push(batch)
      batch = []
      bytes = 0
    }
    batch.push(row)
    bytes += size
  }
  if (batch.length) batches.push(batch)
  return batches
}

// Every page of GET /api/bookmarks (500 rows a page at most), through next_cursor until the list ends (Sol 2026-11-28
// 15:17:47Z: a fixed number of pages refused any larger list for good). A cursor that comes again, or an empty page
// that says more follow, is a broken answer: the read stops there, incomplete. fetchImpl(url) returns a fetch
// Response. Returns { rows, folders, complete, answered, unauthorized }.
export async function fetchAllPages(fetchImpl) {
  const rows = []
  const seen = new Set()
  let folders = null
  let cursor = null
  let answered = false
  const result = (complete, unauthorized = false) => ({ rows, folders: folders || [], complete, answered, unauthorized })
  for (;;) {
    let data
    try {
      const response = await fetchImpl(cursor ? `/api/bookmarks?cursor=${encodeURIComponent(cursor)}` : '/api/bookmarks')
      if (!response.ok) return result(false, response.status === 401)
      data = await response.json()
    } catch {
      return result(false)
    }
    answered = true
    const page = Array.isArray(data?.bookmarks) ? data.bookmarks : []
    rows.push(...page.map(normalizeBookmark))
    if (folders === null) folders = normalizeFolders(data?.folders)
    const next = data?.page?.has_more ? data.page.next_cursor : null
    if (!next) return result(true)
    if (seen.has(next) || page.length === 0) return result(false)
    seen.add(next)
    cursor = next
  }
}
