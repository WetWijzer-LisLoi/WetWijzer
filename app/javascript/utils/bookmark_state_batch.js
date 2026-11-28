// Whether bookmark keys are saved, asked of the server once for every bookmark button that connects in the same task
// (Sol 2026-11-28 13:23:39Z: a signed-in results page sent one check per result row, 31 at once, beside its own
// legislation request). The keys go out together on the array form of GET /api/bookmarks/check, in chunks of at
// most the server's CHECK_LIMIT; each answer is true, false, or null when the check could not be read.
export const CHECK_LIMIT = 200

export function createBookmarkStateBatch({ fetchImpl = (...args) => globalThis.fetch(...args), schedule = (fn) => setTimeout(fn, 0) } = {}) {
  let pending = new Map()
  let scheduled = false

  async function flush() {
    scheduled = false
    const batch = pending
    pending = new Map()
    const keys = [...batch.keys()]
    for (let start = 0; start < keys.length; start += CHECK_LIMIT) {
      const chunk = keys.slice(start, start + CHECK_LIMIT)
      let saved = null
      try {
        const params = new URLSearchParams()
        chunk.forEach((key) => params.append('numacs[]', key))
        const response = await fetchImpl(`/api/bookmarks/check?${params}`, {
          credentials: 'same-origin',
          headers: { Accept: 'application/json' }
        })
        if (response.ok) {
          const data = await response.json()
          if (Array.isArray(data?.bookmarked)) saved = new Set(data.bookmarked)
        }
      } catch {
        saved = null
      }
      chunk.forEach((key) => batch.get(key).forEach((resolve) => resolve(saved ? saved.has(key) : null)))
    }
  }

  return function bookmarkedState(key) {
    return new Promise((resolve) => {
      if (!pending.has(key)) pending.set(key, [])
      pending.get(key).push(resolve)
      if (!scheduled) {
        scheduled = true
        schedule(flush)
      }
    })
  }
}

export const bookmarkedState = createBookmarkStateBatch()
