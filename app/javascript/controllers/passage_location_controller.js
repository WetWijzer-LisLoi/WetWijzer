import { Controller } from "@hotwired/stimulus"
import { prefs } from "../services/preferences_store"
import { indexPassages } from "../utils/passage_location.js"

const HIGHLIGHT = "law-reader-passage"
const PREFERENCE = "article_preferences.show_passage_location"

export default class extends Controller {
  static targets = ["toggle"]

  connect() {
    this.indexes = new WeakMap()
    this.tip = document.createElement("div")
    this.tip.className = "passage-location no-print"
    this.tip.id = "law-reader-passage-location"
    this.tip.setAttribute("role", "tooltip")
    this.tip.setAttribute("data-turbo-temporary", "")
    this.tip.hidden = true
    document.body.append(this.tip)
    // Print CSS hides action controls. Keep the legal-text container printable
    // and delegate these events, including for newly replaced history frames.
    this.listeners = new AbortController()
    const options = { signal: this.listeners.signal }
    this.enabled = false
    prefs.init().then(() => {
      if (!options.signal.aborted) this.setEnabled(prefs.get(PREFERENCE, true) !== false)
    })
    for (const type of ["pointermove", "pointerup"]) {
      this.element.addEventListener(type, event => this.point(event), options)
    }
    this.element.addEventListener("pointerleave", event => { if (event.pointerType !== "touch") this.clear() }, options)
    this.element.addEventListener("pointercancel", () => this.clear(), options)
    this.element.addEventListener("focusin", event => this.focus(event), options)
    this.element.addEventListener("focusout", () => this.clear(), options)
    document.addEventListener("keydown", event => this.key(event), options)
    document.addEventListener("pointerdown", event => { if (!this.element.contains(event.target)) this.clear() }, options)
    window.addEventListener("scroll", () => this.trigger ? this.showKeyboard() : this.clear(), { ...options, passive: true })
    window.addEventListener("resize", () => this.clear(), options)
    this.element.addEventListener("turbo:before-frame-render", () => this.clear(), options)
    document.addEventListener("turbo:before-cache", () => this.clear(), options)
  }

  disconnect() {
    this.listeners.abort()
    this.clear()
    this.tip.remove()
  }

  toggle(event) {
    this.setEnabled(event.currentTarget.checked)
    prefs.set(PREFERENCE, this.enabled)
  }

  setEnabled(enabled) {
    this.enabled = enabled
    for (const input of this.toggleTargets) input.checked = enabled
    if (!enabled) this.clear()
  }

  index(body) {
    if (!this.indexes.has(body)) {
      const number = body.querySelector(".article-number")?.textContent.trim().replace(/\.$/u, "")
      const lang = body.closest("[lang]")?.lang.split("-")[0]
      if (!number || !["nl", "fr", "de"].includes(lang)) return null
      this.indexes.set(body, indexPassages(body, number, lang))
    }
    return this.indexes.get(body)
  }

  point(event) {
    if (!this.enabled) return
    if (event.type === "pointermove" && event.pointerType === "touch") return
    if (event.buttons || !window.getSelection()?.isCollapsed ||
        event.target.closest("a,button,[role=button],.references-section,table,[data-history-diff]")) return this.clear()
    const body = event.target.closest("article .article-content")
    if (!body) return this.clear()
    const { clientX: x, clientY: y } = event
    const node = document.caretPositionFromPoint?.(x, y)?.offsetNode ?? document.caretRangeFromPoint?.(x, y)?.startContainer
    const passage = node && this.index(body)?.byNode.get(node)
    if (!passage) return this.clear()
    if (![...passage.range.getClientRects()].some(rect =>
      x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom)) return this.clear()
    // The existing amendment hover links the changed words to their source note.
    // Keep the passage label, and let that hover own the background.
    const reference = event.target.closest(".reference[data-ref-number]")
    const amendmentHover = reference && !document.body.classList.contains("ww-hide-highlight") &&
      (reference.closest(".reference-inline-highlighted, .reference-highlighted") ||
       (event.pointerType === "mouse" && prefs.get("reference_highlight", true)))
    const paint = !amendmentHover
    if ((this.active === passage && this.painted === paint) || this.dismissed === passage) return
    this.clear()
    this.tip.lang = body.closest("[lang]").lang
    this.show(passage, x, y, { paint })
  }

  focus(event) {
    if (!this.enabled || !event.target.matches(".article-number:focus-visible")) return
    const article = event.target.closest("article")
    const body = article && [...article.querySelectorAll(".article-content")].find(el =>
      !el.closest("[data-history-identifier], [data-history-diff], [hidden]") && el.getClientRects().length)
    const passages = body && this.index(body)?.passages
    if (!passages?.length) return
    this.clear()
    this.trigger = event.target
    this.tip.lang = body.closest("[lang]").lang
    this.passages = passages
    this.position = 0
    this.trigger.setAttribute("aria-keyshortcuts", "ArrowLeft ArrowRight")
    this.trigger.setAttribute("aria-describedby", [this.trigger.getAttribute("aria-describedby"), this.tip.id].filter(Boolean).join(" "))
    this.showKeyboard()
  }

  key(event) {
    if (event.key === "Escape") {
      const dismissed = this.active
      this.clear()
      this.dismissed = dismissed
      return
    }
    if (event.target !== this.trigger || event.altKey || event.metaKey || event.ctrlKey) return
    if (!["ArrowLeft", "ArrowRight"].includes(event.key)) return
    event.preventDefault()
    this.position = Math.min(this.passages.length - 1, Math.max(0, this.position + (event.key === "ArrowRight" ? 1 : -1)))
    this.showKeyboard(true)
  }

  showKeyboard(scrollIntoView = false) {
    const passage = this.passages[this.position]
    const rect = passage.range.getClientRects()[0]
    if (!rect) return
    if (rect.bottom < 0 || rect.top >= window.innerHeight) {
      if (scrollIntoView) window.scrollBy(0, rect.top - window.innerHeight / 3)
      else this.tip.hidden = true
      return
    }
    this.show(passage, rect.left, Math.min(window.innerHeight - 36, Math.max(4, rect.bottom)), { keyboard: true })
  }

  show(passage, x, y, { keyboard = false, paint = true } = {}) {
    this.dismissed = null
    this.active = passage
    this.painted = paint
    if (paint && window.CSS?.highlights) CSS.highlights.set(HIGHLIGHT, new Highlight(passage.range))
    this.tip.textContent = keyboard && this.passages.length > 1 ? `${passage.label}　← →` : passage.label
    this.tip.hidden = false
    this.tip.style.left = `${Math.max(6, Math.min(x, document.documentElement.clientWidth - this.tip.offsetWidth - 6))}px`
    this.tip.style.top = `${y + 15 + this.tip.offsetHeight <= window.innerHeight ? y + 15 : Math.max(6, y - this.tip.offsetHeight - 12)}px`
  }

  clear() {
    if (this.trigger) {
      const ids = (this.trigger.getAttribute("aria-describedby") || "").split(/\s+/).filter(id => id !== this.tip.id)
      if (ids.length) this.trigger.setAttribute("aria-describedby", ids.join(" "))
      else this.trigger.removeAttribute("aria-describedby")
      this.trigger.removeAttribute("aria-keyshortcuts")
    }
    this.active = this.trigger = this.dismissed = this.passages = null
    this.tip.hidden = true
    window.CSS?.highlights?.delete(HIGHLIGHT)
  }
}
