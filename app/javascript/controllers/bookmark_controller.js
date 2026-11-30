/**
 * Bookmark Controller
 * 
 * Manages server-side bookmarks for laws. Requires user login.
 * Bookmarks are stored in the user's profile via /api/bookmarks.
 * No localStorage or sessionStorage is used.
 * 
 * GDPR: Bookmarks may contain sensitive legal topic information.
 * Storage requires explicit user action (clicking bookmark button).
 * Legal basis: Art. 6(1)(b) - necessary for requested service.
 * 
 * @example
 * <button data-controller="bookmark" 
 *         data-bookmark-numac-value="2024001234"
 *         data-bookmark-title-value="Wet van 15 januari 2024"
 *         data-bookmark-add-label-value="Bladwijzer toevoegen"
 *         data-bookmark-remove-label-value="Bladwijzer verwijderen"
 *         data-action="click->bookmark#toggle"
 *         aria-label="Bladwijzer" aria-pressed="false" title="Bladwijzer toevoegen">
 *   <svg data-bookmark-target="icon" aria-hidden="true">…</svg>
 * </button>
 */
import { Controller } from "@hotwired/stimulus"
import { showToast } from '../utils/toast.js'
import { uiText } from '../utils/ui_translations.js'
import { prefs } from '../services/preferences_store.js'
import { bookmarkedState } from '../utils/bookmark_state_batch.js'

export default class extends Controller {
  static targets = ["icon", "count", "list", "emptyMessage", "exportBtn", "importInput"]
  static values = {
    numac: String,
    title: String,
    // The item's own page (a result row is not on it); the current page when absent.
    url: String,
    // The tooltip in each state, which names what a press does (bookmarks.add, bookmarks.remove).
    addLabel: String,
    removeLabel: String
  }

  connect() {
    // Load bookmark state from server for this numac
    this._bookmarked = false
    this._bookmarksCache = null
    // The read numbers keep counting for the lifetime of the controller instance. Sol 2026-11-30 18:26:18Z: connect()
    // restarted them, so after a disconnect and a reconnect of the same element a read begun before them took the
    // number of the new read, and its older answer flipped the button back.
    this._stateReads ??= 0

    if (prefs.isLoggedIn()) {
      this.checkBookmarkState()
    }
    
    this.updateUI()
    
    // Listen for custom bookmark events (from other controllers/components)
    this._onBookmarkUpdate = this.handleBookmarkUpdate.bind(this)
    document.addEventListener('bookmark:updated', this._onBookmarkUpdate)
  }

  disconnect() {
    document.removeEventListener('bookmark:updated', this._onBookmarkUpdate)
  }

  async toggle(event) {
    event?.preventDefault?.()
    event?.stopPropagation?.()
    
    if (!prefs.isLoggedIn()) {
      showToast(uiText('bookmarkLogin'))
      return
    }
    
    const numac = this.numacValue
    if (!numac) return
    
    try {
      const csrfToken = document.querySelector('meta[name="csrf-token"]')?.content
      
      if (this._bookmarked) {
        // Remove bookmark via API
        const response = await fetch(`/api/bookmarks/${encodeURIComponent(numac)}`, {
          method: 'DELETE',
          credentials: 'same-origin',
          headers: {
            'Accept': 'application/json',
            ...(csrfToken ? { 'X-CSRF-Token': csrfToken } : {})
          }
        })
        if (response.ok) {
          this._bookmarked = false
          this.outdateStateReads()
          showToast(uiText('bookmarkRemoved'))
        } else {
          this.reportRejectedWrite(response)
        }
      } else {
        // Add bookmark via API
        const response = await fetch('/api/bookmarks', {
          method: 'POST',
          credentials: 'same-origin',
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
            ...(csrfToken ? { 'X-CSRF-Token': csrfToken } : {})
          },
          body: JSON.stringify({
            numac: numac,
            title: this.titleValue || '',
            url: this.urlValue ? new URL(this.urlValue, window.location.origin).href : window.location.href
          })
        })
        if (response.ok) {
          this._bookmarked = true
          this.outdateStateReads()
          showToast(uiText('bookmarkAdded'))
        } else {
          this.reportRejectedWrite(response)
        }
      }
    } catch (e) {
      console.warn('Bookmark toggle failed:', e)
      showToast(uiText('bookmarkSaveFailed'))
    }
    
    this.updateUI()
    this.dispatchUpdate()
  }

  // Every button of the page is asked about in one request (utils/bookmark_state_batch.js); a check that could not
  // be read leaves the button as it is. Only the latest read counts (Sol 2026-11-30 16:01:54Z): an older answer that
  // arrived later, or a read begun before a successful save or removal, flipped the button back, and the next press
  // then sent the wrong request.
  async checkBookmarkState() {
    if (!this.numacValue) return

    const read = this.outdateStateReads()
    const saved = await bookmarkedState(this.numacValue)
    if (saved === null || read !== this._stateReads) return
    this._bookmarked = saved
    this.updateUI()
  }

  // Every read begun before this call is outdated; returns the number of the next read.
  outdateStateReads() {
    this._stateReads = (this._stateReads || 0) + 1
    return this._stateReads
  }

  // A save or removal the server refused keeps the button as it was. An expired session (401) is asked to log in
  // again; any other refusal gets the message the bookmarks page shows for a write it could not make (Sol 16:01:54Z:
  // a refused write gave no feedback).
  reportRejectedWrite(response) {
    showToast(uiText(response?.status === 401 ? 'bookmarkLogin' : 'bookmarkWriteFailed'))
  }

  // Private methods
  
  isBookmarked() {
    return this._bookmarked
  }

  // The button is a toggle (WAI-ARIA APG, Button pattern). aria-pressed on the button itself carries the state, the
  // button keeps one name in both states (aria-label, bookmarks.toggle), and only the tooltip says what a press does.
  // Sol 2026-11-30 11:56:22Z: a saved result showed the filled icon but still read "Bladwijzer toevoegen", also after
  // a reload, and the pressed state was set on the icon, which is not the control.
  updateUI() {
    const isBookmarked = this.isBookmarked()
    this.element.setAttribute('aria-pressed', isBookmarked.toString())
    const tooltip = isBookmarked ? this.removeLabelValue : this.addLabelValue
    if (tooltip) this.element.setAttribute('title', tooltip)
    // Update icon if present
    if (this.hasIconTarget) {
      this.iconTarget.classList.toggle('bookmarked', isBookmarked)
      // Fill the SVG when bookmarked for visual clarity
      this.iconTarget.setAttribute('fill', isBookmarked ? 'currentColor' : 'none')
      // Apply accent color when bookmarked
      const btn = this.iconTarget.closest('button') || this.iconTarget.parentElement
      if (btn) {
        btn.classList.toggle('text-(--accent-500)', isBookmarked)
        btn.classList.toggle('dark:text-(--accent-400)', isBookmarked)
      }
    }
  }

  handleBookmarkUpdate() {
    if (prefs.isLoggedIn()) {
      this.checkBookmarkState()
    }
  }

  dispatchUpdate() {
    document.dispatchEvent(new CustomEvent('bookmark:updated'))
  }

  escapeHtml(str) {
    const div = document.createElement('div')
    div.textContent = str
    return div.innerHTML
  }

}
