import { Controller } from "@hotwired/stimulus"
import { revealCollapsedAncestors } from "../utils/reveal_target.js"
import { historyControlInView, readerActionSince, requestedHistoryPicker } from "../utils/settle_scroll.js"

// An address may name an article as it is printed: "#art-1/1", "#Art.1/1", "#artikel-1.1.2" (owner, 2026-12-07: a
// mail citing "Artikel 1/1, 3°/1 van het besluit van 23 mei 2003" could only link the decision). The page gives
// its articles the ids the server writes (ApplicationHelper#normalize_article_token: lower case, ".", "/", ":" and,
// since 1.3.15, "_" as "-": the Walloon "D_IV.81" is art-d-iv-81), so a fragment that names no element is read that
// way, and kept as written when no article has that id.
export function articleFragmentId(fragment) {
  let id = String(fragment || '').replace(/^#/, '')
  try { id = decodeURIComponent(id) } catch (_) { /* the id as written */ }
  if (!id || document.getElementById(id)) return id
  const printed = id.match(/^art(?:ikel|icle)?[\s._-]*(.+)$/i)
  if (!printed) return id
  const number = printed[1].toLowerCase().replace(/[./:_]+/g, '-').replace(/[^a-z0-9-]/g, '').replace(/-+/g, '-')
    .replace(/^-|-$/g, '')
  const canonical = `art-${number}`
  return number && document.getElementById(canonical) ? canonical : id
}

// Handles navigation to article anchors in lazy-loaded content
// Ensures articles are loaded before attempting to navigate to fragment
export default class extends Controller {
  static targets = ["frame"]
  
  connect() {
    // On page load, if URL has a fragment, ensure articles are loaded
    this.handleInitialFragment()
  }

  disconnect() {
    this.cancelPendingNavigation()
  }

  // A jump still waiting for the articles is dropped when the reader leaves the law: Turbo renders the next page in its
  // place, and the jump would write this law's anchor into that page's address as a history entry of its own (Sol
  // 2026-11-21 10:58:04Z, found going Back and Forward through another page: "/faq#art-2" kept Back on that page).
  cancelPendingNavigation() {
    if (this.pendingLoad) this.pendingLoad.frame.removeEventListener('turbo:frame-load', this.pendingLoad.handler)
    if (this.pendingFrameId) globalThis.cancelAnimationFrame?.(this.pendingFrameId)
    this.readerActed?.()
    this.readerActed = null
    this.pendingLoad = null
    this.pendingFrameId = null
  }
  
  handleInitialFragment() {
    const hash = window.location.hash
    
    // Turbo owns the eager request, including the interval between inserting its HTML and frame-load.
    if (!hash || !this.hasFrameTarget) return

    this.loadFrameAndNavigate(hash)
  }
  
  // Intercepts TOC link clicks to ensure articles are loaded first
  handleClick(event) {
    const link = event.currentTarget
    const hash = link.hash
    
    // No fragment = let browser handle normally
    if (!hash) return
    
    // Check if target anchor exists in DOM
    const targetElement = document.getElementById(articleFragmentId(hash))
    
    if (targetElement) {
      // Target exists, navigate immediately
      event.preventDefault()
      this.cancelPendingNavigation()
      this.navigateToHash(hash)
      return
    }
    
    // Target doesn't exist yet - articles not loaded
    // Prevent default, load frame, then navigate
    event.preventDefault()
    this.loadFrameAndNavigate(hash, link)
  }
  
  loadFrameAndNavigate(hash, link = null) {
    if (!this.hasFrameTarget) return
    
    const frame = this.frameTarget
    this.cancelPendingNavigation()
    const failed = frame.querySelector(':scope > [data-frame-status-error]')
    if (!frame.src || (frame.hasAttribute('complete') && !failed)) return
    const address = window.location.href
    this.readerActed = readerActionSince()

    // First scroll to the loading section to show articles are loading
    if (link) this.scrollToLoadingSection()

    // Set up one-time listener for frame load
    const handleLoad = (event) => {
      if (event.target !== frame) return
      frame.removeEventListener('turbo:frame-load', handleLoad)
      this.pendingLoad = null

      // Wait a tick for DOM to settle, then navigate to target, unless the law has left the page meanwhile, or its
      // address already has: a Back or Forward moves the address before Turbo replaces the page, also to another
      // archive date or language of the same law (Sol 2026-11-21 11:28:09Z: a query, not only a path)
      this.pendingFrameId = requestAnimationFrame(() => {
        this.pendingFrameId = null
        const acted = this.readerActed()
        this.readerActed = null
        if (acted) return
        if (frame.isConnected === false || this.element?.isConnected === false) return
        if (window.location.href !== address) return
        this.navigateToHash(this.currentHash(hash, link), !link)
      })
    }

    this.pendingLoad = { frame, handler: handleLoad }
    frame.addEventListener('turbo:frame-load', handleLoad)
    
    // An explicit retry is appropriate after a failure. Restarting a healthy eager request can
    // repaint the original article over a history step the reader has already taken.
    if (failed && !frame.hasAttribute('busy')) frame.reload()
    else if (frame.loading === 'lazy') frame.loading = 'eager'
  }
  
  // Once the frame has loaded, toc-targets (WW-UI-02) may have pointed the
  // clicked link, or the link an old deep link names, at another element.
  currentHash(hash, link) {
    if (link) return link.hash || hash
    const moved = document.querySelector(`a[data-toc-original-href="${CSS.escape(hash)}"]`)
    return (moved && moved.hash) || hash
  }

  scrollToLoadingSection() {
    // Scroll to the "loading articles" section to show user that content is being loaded
    const loadingSection = document.getElementById('tekst')
    if (loadingSection) {
      loadingSection.scrollIntoView({ behavior: 'smooth', block: 'start' })
    }
  }
  
  navigateToHash(hash, initial = false) {
    // The folded sections around the target open first, also when the address already names it: no hashchange
    // follows then, and the contents tracker opens them only on a hashchange (Sol, on live 1.1.25, 09:08:16Z: Book 8
    // folded at #art-8-34, then the contents link Art. 8.34-8.37 left the article hidden).
    let id = String(hash || '').replace(/^#/, '')
    try { id = decodeURIComponent(id) } catch (_) { /* the id as written */ }
    const canonical = articleFragmentId(id)
    if (canonical !== id) {
      id = canonical
      hash = `#${canonical}`
      try { window.history.replaceState(window.history.state, '', hash) } catch (_) { /* the address as written */ }
    }
    const folded = id && document.getElementById(id)
    if (folded) revealCollapsedAncestors(folded)
    if (initial && historyControlInView(requestedHistoryPicker(folded))) return
    // Update URL hash (this will trigger browser scroll)
    window.location.hash = hash
    
    // Fallback: manually scroll to element if browser doesn't auto-scroll
    const target = id && document.getElementById(id)
    if (target) {
      target.scrollIntoView({ behavior: 'auto', block: 'start' })
    }
  }
}
