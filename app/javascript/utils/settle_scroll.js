// After the page scrolls to a fragment's article, content above it can still change size and carry the article off
// the screen. Sol, on live 1.1.19: an amendment link opened in a new tab, /laws/2023048423?language_id=1#art-83, left
// art-83 at -296 px with the hash kept, while a reload and the contents link both landed it at 96 px. What changed
// size above it was not established. For a short while after the scroll the article is put back at the top whenever it
// drifts, until the reader scrolls, types, touches or clicks: the reader's own scrolling always wins.
const DRIFT_PX = 4
const STOP_EVENTS = ['wheel', 'touchstart', 'keydown', 'mousedown', 'click']
const LISTEN = { passive: true, capture: true }

// Only the expanded picker belonging to the article named by this history link.
// A section heading can contain articles with other open pickers.
export function requestedHistoryPicker (article, win = window) {
  if (!article?.hasAttribute?.('data-article-scope')) return null
  const key = new URLSearchParams(win.location.search).get('history_focus')?.split(':')[0]
  if (!key) return null
  const picker = article.querySelector('[data-history-picker]')
  return picker?.dataset.historyPicker === key ? picker : null
}

// Before frame-load the browser may have already positioned an actionable
// control under the pointer. A control covered by a fixed header does not count.
export function historyControlInView (picker, win = window) {
  if (!picker) return false
  for (const control of picker.querySelectorAll('[data-history-step], [data-history-autofocus]')) {
    const box = control.getBoundingClientRect()
    if (box.width <= 0 || box.height <= 0 || box.top < 0 || box.bottom > win.innerHeight ||
        box.left < 0 || box.right > win.innerWidth) continue
    const hit = picker.ownerDocument.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2)
    if (control.contains(hit)) return true
  }
  return false
}

// Whether the reader can still see the element. A target the reader folded away, or one taken out of the page, is
// not held: in Chrome (2026-11-11) the settling held a folded #art-3 for its whole time and moved the page back to it
// every frame, against any other scroll. Without checkVisibility the element counts as shown, as before.
function shown (element) {
  if (element.isConnected === false) return false
  if (typeof element.checkVisibility !== 'function') return true
  return element.checkVisibility({ visibilityProperty: true, checkVisibilityCSS: true })
}

// Starts listening for the reader's own scrolling, typing, touching or clicking; the function returned stops listening
// and tells whether any came. A deferred scroll asks it first: the reader who acted in between keeps the page.
export function readerActionSince (win = window) {
  let acted = false
  const mark = () => { acted = true }
  STOP_EVENTS.forEach(name => win.addEventListener(name, mark, LISTEN))
  return () => {
    STOP_EVENTS.forEach(name => win.removeEventListener(name, mark, LISTEN))
    return acted
  }
}

export function settleOnTarget (element, {
  win = window,
  durationMs = 3000,
  now = () => Date.now(),
  frame = callback => win.requestAnimationFrame(callback)
} = {}) {
  if (!element) return () => {}
  const expected = element.getBoundingClientRect().top
  const deadline = now() + durationMs
  let stopped = false
  const stop = () => {
    if (stopped) return
    stopped = true
    STOP_EVENTS.forEach(name => win.removeEventListener(name, stop, LISTEN))
  }
  STOP_EVENTS.forEach(name => win.addEventListener(name, stop, LISTEN))
  const check = () => {
    if (stopped) return
    if (now() > deadline || !shown(element)) { stop(); return }
    if (Math.abs(element.getBoundingClientRect().top - expected) > DRIFT_PX) {
      element.scrollIntoView({ behavior: 'auto', block: 'start', inline: 'nearest' })
    }
    frame(check)
  }
  frame(check)
  return stop
}
