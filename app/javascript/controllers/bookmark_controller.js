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
 *         data-action="click->bookmark#toggle">
 *   <span data-bookmark-target="icon">☆</span>
 * </button>
 */
import { Controller } from "@hotwired/stimulus"
import { showToast } from '../utils/toast'
import { uiText } from '../utils/ui_translations'
import { prefs } from '../services/preferences_store'
import { bookmarkedState } from '../utils/bookmark_state_batch'

export default class extends Controller {
  static targets = ["icon", "count", "list", "emptyMessage", "exportBtn", "importInput"]
  static values = {
    numac: String,
    title: String,
    // The item's own page (a result row is not on it); the current page when absent.
    url: String
  }

  connect() {
    // Load bookmark state from server for this numac
    this._bookmarked = false
    this._bookmarksCache = null
    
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
          showToast(uiText('bookmarkRemoved'))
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
          showToast(uiText('bookmarkAdded'))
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
  // be read leaves the button as it is.
  async checkBookmarkState() {
    if (!this.numacValue) return

    const saved = await bookmarkedState(this.numacValue)
    if (saved === null) return
    this._bookmarked = saved
    this.updateUI()
  }

  // Private methods
  
  isBookmarked() {
    return this._bookmarked
  }

  updateUI() {
    // Update icon if present
    if (this.hasIconTarget) {
      const isBookmarked = this.isBookmarked()
      this.iconTarget.classList.toggle('bookmarked', isBookmarked)
      this.iconTarget.setAttribute('aria-pressed', isBookmarked.toString())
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
