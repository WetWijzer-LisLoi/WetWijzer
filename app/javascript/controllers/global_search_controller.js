import { Controller } from "@hotwired/stimulus"
import { getLocale } from '../utils/locale'
import { uiText } from '../utils/ui_translations'

// ═══════════════════════════════════════════════════════════════════
// Global Search - Tabbed autocomplete with instant article lookup
// Tabs: Alles | Wetgeving | Rechtspraak | Adviezen | Dossiers
// ═══════════════════════════════════════════════════════════════════

export default class extends Controller {
  static targets = ["input", "results"]
  static values = { url: String }

  connect() {
    this.timeout = null
    this.abortController = null
    this.activeTab = 'all'
    this.lastData = null
    this.selectedIndex = -1
    this.handleOutsidePointer = (event) => this.closeOnOutsidePointer(event)
    document.addEventListener('pointerdown', this.handleOutsidePointer, true)
    this.sourceForm = this.inputTarget.form
    this.handleSourceChange = (event) => {
      if (!event.target.matches('input[type="checkbox"][data-source-filters-target]')) return
      this.clearTimeout()
      this.abortRequest()
      this.lastData = null
      this._tabInitialized = false
      this.hideResults()
    }
    this.sourceForm?.addEventListener('change', this.handleSourceChange)
  }

  disconnect() {
    this.clearTimeout()
    this.abortRequest()
    document.removeEventListener('pointerdown', this.handleOutsidePointer, true)
    this.sourceForm?.removeEventListener('change', this.handleSourceChange)
  }

  search() {
    const query = this.inputTarget.value.trim()

    if (query.length < 2) {
      this.clearTimeout()
      this.abortRequest()
      this.lastData = null
      this.hideResults()
      return
    }

    this.clearTimeout()
    this.timeout = setTimeout(() => this.performSearch(query), 180)
  }

  async performSearch(query) {
    this.abortRequest()
    const request = new AbortController()
    this.abortController = request
    const params = new URLSearchParams({ q: query })
    const checked = []
    for (const checkbox of this.sourceForm?.querySelectorAll('input[type="checkbox"][data-source-filters-target]') || []) {
      params.set(checkbox.name, checkbox.checked ? '1' : '0')
      if (checkbox.checked) checked.push(checkbox.dataset.sourceFiltersTarget)
    }

    try {
      const response = await fetch(`/api/search?${params}`, {
        signal: request.signal,
        headers: { 'Accept': 'application/json' }
      })

      if (!response.ok) throw new Error('Search failed')

      const data = await response.json()
      if (request.signal.aborted) return
      this.lastData = data
      // Only reset to initial tab on first search, not on every keystroke
      if (!this._tabInitialized) {
        this.activeTab = checked.length === 1 ? checked[0] : 'all'
        this._tabInitialized = true
      }
      this.selectedIndex = -1
      this.renderResults(data)
    } catch (e) {
      if (e.name !== 'AbortError') {
        console.error('Global search error:', e)
      }
    }
  }

  // ── Tab switching (client-side, no re-fetch) ──

  switchTab(event) {
    event.preventDefault()
    const tab = event.currentTarget.dataset.tab
    if (!tab || tab === this.activeTab) return

    this.activeTab = tab
    this.selectedIndex = -1
    if (this.lastData) this.renderResults(this.lastData)
  }

  // ── Render ──

  renderResults(data) {
    const hasArticles = data.articles?.length > 0
    const hasLegislation = data.legislation?.length > 0
    const hasJurisprudence = data.jurisprudence?.length > 0
    const hasOpinions = data.opinions?.length > 0
    const hasParliamentary = data.parliamentary?.length > 0

    if (!hasArticles && !hasLegislation && !hasJurisprudence && !hasOpinions && !hasParliamentary) {
      this.resultsTarget.innerHTML = `
        <div class="p-4 text-sm text-gray-500 dark:text-gray-400">
          ${this.noResultsText()}
        </div>
      `
      this.showResults()
      return
    }

    // Count results per tab
    const counts = {
      all: (data.articles?.length || 0) + (data.legislation?.length || 0) + (data.jurisprudence?.length || 0) + (data.opinions?.length || 0) + (data.parliamentary?.length || 0),
      legislation: (data.articles?.length || 0) + (data.legislation?.length || 0),
      jurisprudence: data.jurisprudence?.length || 0,
      opinions: data.opinions?.length || 0,
      parliamentary: data.parliamentary?.length || 0
    }

    let html = this.renderTabs(counts)

    // Filter by active tab
    const tab = this.activeTab

    if ((tab === 'all' || tab === 'legislation') && hasArticles) {
      html += this.renderSection(
        this.articleLabel(),
        data.articles,
        'article',
        null, // No "view all" for article matches
        false // No border-bottom separator needed inside
      )
    }

    if ((tab === 'all' || tab === 'legislation') && hasLegislation) {
      html += this.renderSection(
        this.legislationLabel(),
        data.legislation,
        'law',
        `/?q=${encodeURIComponent(data.query)}`,
        hasJurisprudence || hasOpinions || hasParliamentary
      )
    }

    if ((tab === 'all' || tab === 'jurisprudence') && hasJurisprudence) {
      html += this.renderSection(
        this.jurisprudenceLabel(),
        data.jurisprudence,
        'case',
        `/search?q=${encodeURIComponent(data.query)}&amp;sources[]=jurisprudence`,
        hasOpinions || hasParliamentary
      )
    }

    if ((tab === 'all' || tab === 'opinions') && hasOpinions) {
      html += this.renderSection(
        this.tabLabel('opinions'),
        data.opinions,
        'article',
        `/search?q=${encodeURIComponent(data.query)}&amp;sources[]=opinions`,
        hasParliamentary
      )
    }

    if ((tab === 'all' || tab === 'parliamentary') && hasParliamentary) {
      html += this.renderSection(
        this.parliamentaryLabel(),
        data.parliamentary,
        'doc',
        data.parliamentary.some(item => item.related_law)
          ? `/search?q=${encodeURIComponent(data.query)}&amp;sources[]=parliamentary`
          : `/parliamentary_work?q=${encodeURIComponent(data.query)}`,
        false
      )
    }

    // Empty tab state
    if (!html.includes('gs-item')) {
      html += `<div class="p-4 text-sm text-gray-500 dark:text-gray-400">${this.noResultsText()}</div>`
    }

    this.resultsTarget.innerHTML = html
    this.showResults()

    // Bind tab clicks
    this.resultsTarget.querySelectorAll('[data-tab]').forEach(tab => {
      tab.addEventListener('click', (e) => this.switchTab(e))
    })
  }

  renderTabs(counts) {
    const tabs = [
      { key: 'all',           label: this.tabLabel('all'),           count: counts.all },
      { key: 'legislation',   label: this.tabLabel('legislation'),   count: counts.legislation },
      { key: 'jurisprudence', label: this.tabLabel('jurisprudence'), count: counts.jurisprudence },
      { key: 'opinions',      label: this.tabLabel('opinions'),      count: counts.opinions },
      { key: 'parliamentary', label: this.tabLabel('parliamentary'), count: counts.parliamentary }
    ]

    const tabsHtml = tabs
      .filter(t => t.count > 0 || t.key === 'all')
      .map(t => {
        const isActive = t.key === this.activeTab
        const cls = isActive
          ? 'gs-tab gs-tab-active'
          : 'gs-tab'
        return `<button class="${cls}" data-tab="${t.key}">${t.label}${t.count > 0 ? ` <span class="gs-tab-count">${t.count}</span>` : ''}</button>`
      })
      .join('')

    return `<div class="gs-tabs">${tabsHtml}</div>`
  }

  renderSection(label, items, type, viewAllUrl, hasBorder) {
    const borderClass = hasBorder ? 'border-b border-gray-200 dark:border-gray-700' : ''
    const viewAllLink = viewAllUrl
      ? `<a href="${viewAllUrl}" class="text-xs text-(--accent-600) hover:underline">${this.viewAllText()}</a>`
      : ''

    return `
      <div class="p-2 ${borderClass}">
        <div class="flex items-center justify-between px-2">
          <span class="gs-section-label">${label}</span>
          ${viewAllLink}
        </div>
        <div class="mt-1">
          ${items.map(item => this.renderItem(item, type)).join('')}
        </div>
      </div>
    `
  }

  renderItem(item, type) {
    const icon = this.iconFor(type)
    return `
      <a href="${this.escapeAttribute(item.url)}" class="gs-item">
        <span class="shrink-0 mt-0.5 text-gray-400">${icon}</span>
        <div class="min-w-0 flex-1">
          <div class="gs-item-title">${this.escapeHtml(item.title)}</div>
          <div class="gs-item-sub">${this.escapeHtml(item.subtitle || '')}</div>
        </div>
      </a>
    `
  }

  // ── Keyboard navigation ──

  // Return and the arrows follow what the list shows (Sol, on live 1.1.19, 16:24:35Z: with nothing chosen, Return
  // closed the list and searched nothing; then Down chose an item in the hidden list and the next Return opened it).
  // Return with a visible item chosen opens it; otherwise Return searches, as the Search button does. An arrow while
  // the list is hidden shows it again, with nothing chosen.
  handleKeydown(event) {
    if (event.key === 'Escape') {
      this.hideResults()
      this.inputTarget.blur()
      return
    }

    const open = !this.resultsTarget.classList.contains('hidden')
    const items = open ? this.resultsTarget.querySelectorAll('.gs-item') : []

    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      if (!open) {
        if (!this.lastData) return
        event.preventDefault()
        this.selectedIndex = -1
        this.renderResults(this.lastData)
        return
      }
      if (!items.length) return
      event.preventDefault()
      const step = event.key === 'ArrowDown' ? 1 : -1
      this.selectedIndex = Math.max(-1, Math.min(this.selectedIndex + step, items.length - 1))
      this.highlightItem(items)
    } else if (event.key === 'Enter') {
      event.preventDefault()
      if (open && this.selectedIndex >= 0 && items[this.selectedIndex]) {
        items[this.selectedIndex].click()
        return
      }
      this.hideResults()
      const form = this.inputTarget.form
      if (!form) return
      const submitter = form.querySelector('[type="submit"]')
      if (typeof form.requestSubmit === 'function') form.requestSubmit(submitter || undefined)
      else form.submit()
    }
  }

  // Escape with the focus inside the list (a suggestion or "Bekijk alle" reached by Tab) closes it and returns to
  // the field, the query kept. It left the list open (Sol, on live 1.1.19, 14:26:18Z).
  handleResultsKeydown(event) {
    if (event.key !== 'Escape') return
    event.preventDefault()
    this.hideResults()
    this.inputTarget.focus()
  }

  highlightItem(items) {
    items.forEach((el, i) => {
      const active = i === this.selectedIndex
      el.classList.toggle('gs-item-active', active)
      if (!el.id) el.id = `gs-option-${i}`
      el.setAttribute('aria-selected', String(active))
    })
    if (this.selectedIndex >= 0) {
      items[this.selectedIndex]?.scrollIntoView({ block: 'nearest' })
      this.inputTarget.setAttribute('aria-activedescendant', items[this.selectedIndex].id)
    } else {
      this.inputTarget.removeAttribute('aria-activedescendant')
    }
  }

  // ── Visibility ──

  showResults() {
    this.resultsTarget.classList.remove('hidden')
  }

  // A hidden list keeps no chosen item.
  hideResults() {
    this.resultsTarget.classList.add('hidden')
    this.selectedIndex = -1
    this.resultsTarget.querySelectorAll?.('.gs-item-active')?.forEach(el => el.classList.remove('gs-item-active'))
    this.inputTarget?.removeAttribute?.('aria-activedescendant')
  }

  close() {
    this.hideResults()
  }

  // Sol, on live 1.1.15: a full-screen backdrop closed the suggestions on a click, and so took the click meant for
  // Search; a NUMAC or an ECLI searched by mouse left the page as it was. A press outside the field and its list now
  // closes the list and goes on to whatever it was meant for.
  closeOnOutsidePointer(event) {
    if (this.resultsTarget.classList.contains('hidden')) return
    const target = event.target
    if (this.inputTarget.contains(target) || this.resultsTarget.contains(target)) return
    this.hideResults()
  }

  // ── Helpers ──

  clearTimeout() {
    if (this.timeout) {
      clearTimeout(this.timeout)
      this.timeout = null
    }
  }

  abortRequest() {
    if (this.abortController) {
      this.abortController.abort()
      this.abortController = null
    }
  }

  escapeHtml(text) {
    const div = document.createElement('div')
    div.textContent = text
    return div.innerHTML
  }

  // WW-SEC-15: escapeHtml leaves quotes alone (a text node never escapes
  // them), so an attribute value gets its own escaping.
  escapeAttribute(text) {
    return String(text ?? '')
      .replace(/&/g, '&amp;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
  }

  // ── Icons ──

  iconFor(type) {
    switch (type) {
      case 'article': return this.articleIcon()
      case 'law':     return this.lawIcon()
      case 'case':    return this.caseIcon()
      case 'doc':     return this.docIcon()
      default:        return this.lawIcon()
    }
  }

  articleIcon() {
    return `<svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M7 21h10a2 2 0 002-2V9.414a1 1 0 00-.293-.707l-5.414-5.414A1 1 0 0012.586 3H7a2 2 0 00-2 2v14a2 2 0 002 2z"/><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M13 3v5a1 1 0 001 1h5"/><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M9 13h6m-6 4h4"/></svg>`
  }

  lawIcon() {
    return `<svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M9 12h6m-6 4h6m2 5H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z"/></svg>`
  }

  caseIcon() {
    return `<svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M3 6l3 1m0 0l-3 9a5.002 5.002 0 006.001 0M6 7l3 9M6 7l6-2m6 2l3-1m-3 1l-3 9a5.002 5.002 0 006.001 0M18 7l3 9m-3-9l-6-2m0-2v2m0 16V5m0 16H9m3 0h3"/></svg>`
  }

  docIcon() {
    return `<svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 21V5a2 2 0 00-2-2H7a2 2 0 00-2 2v16m14 0h2m-2 0h-5m-9 0H3m2 0h5M9 7h1m-1 4h1m4-4h1m-1 4h1m-5 10v-5a1 1 0 011-1h2a1 1 0 011 1v5m-4 0h4"/></svg>`
  }

  // ── Localized strings ──

  get locale() {
    return getLocale()
  }

  tabLabel(key) {
    const labels = {
      nl: { all: 'Alles', legislation: 'Wetgeving', jurisprudence: 'Rechtspraak', opinions: 'Adviezen', parliamentary: 'Dossiers' },
      fr: { all: 'Tout', legislation: 'Législation', jurisprudence: 'Jurisprudence', opinions: 'Avis', parliamentary: 'Dossiers' },
      de: { all: 'Alle', legislation: 'Gesetzgebung', jurisprudence: 'Rechtsprechung', opinions: 'Gutachten', parliamentary: 'Dossiers' },
      en: { all: 'All', legislation: 'Legislation', jurisprudence: 'Case law', opinions: 'Advisory opinions', parliamentary: 'Parliamentary work' }
    }
    return (labels[this.locale] || labels.nl)[key] || key
  }

  articleLabel() {
    return uiText('articles')
  }

  legislationLabel() {
    return uiText('legislation')
  }

  jurisprudenceLabel() {
    return uiText('jurisprudence')
  }

  parliamentaryLabel() {
    return uiText('parliamentary')
  }

  viewAllText() {
    return uiText('viewAll')
  }

  noResultsText() {
    return uiText('noResults')
  }
}
