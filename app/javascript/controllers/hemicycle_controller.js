import { Controller } from "@hotwired/stimulus"
import { hemicycleSeats, seatHitPolygon } from "../utils/hemicycle_layout.js"

/**
 * Hemicycle Controller
 *
 * Renders an interactive SVG hemicycle (semicircular parliament seating chart).
 * Clicking a party highlights its seats and shows speakers in a detail panel.
 *
 * Values:
 *   parties:  [{ party, seats, color, involved }]
 *   members:  [{ name, party }]
 *   votes:    [{ ref, result }]  - article/amendment vote details
 *   result:   String - final result text (e.g. "aangenomen")
 */

// Every word the hemicycle writes, in the interface language (the page's lang). It was Dutch on every site (Sol, on
// live 1.1.27, 19:31:47Z: lisloi.be showed "betrokken bij debat ... niet betrokken - klik voor details"). Party and
// speaker names are the document's and stay as they are.
export const HEMICYCLE_TEXT = {
  nl: {
    seats: n => `${n} zetels`, seatsInChamber: n => `${n} zetels in de Kamer`,
    results: n => `Stemmingsresultaten (${n} ${n === 1 ? 'stemming' : 'stemmingen'})`,
    unanimousTitle: n => `${n} eenparig aangenomen`, adoptedTitle: n => `${n} aangenomen (niet-eenparig)`, rejectedTitle: n => `${n} verworpen`,
    unanimous: n => `${n} eenparig`, majority: n => `${n} meerderheid`, rejected: n => `${n} verworpen`,
    involved: 'betrokken bij debat', notInvolved: 'niet betrokken', notInvolvedHint: 'niet betrokken - klik voor details',
    speakers: 'Sprekers in dit debat:',
    noSpeakers: 'De tekst vermeldt deze partij zonder een spreker te noemen.',
    mentioned: 'vermeld', unmentioned: 'niet vermeld', unmentionedHint: 'niet vermeld - klik voor details',
    signatories: 'Ondertekenaars van het amendement:',
    noSignatories: 'Het amendement noemt geen ondertekenaar voor deze partij.',
    absentFromAmendment: 'Deze partij wordt niet vermeld in het amendement.',
    notMentioned: 'Deze partij werd niet vermeld in het verslag van deze commissievergadering.'
  },
  fr: {
    seats: n => `${n} sièges`, seatsInChamber: n => `${n} sièges à la Chambre`,
    results: n => `Résultats des votes (${n} ${n === 1 ? 'vote' : 'votes'})`,
    unanimousTitle: n => `${n} adoptés à l'unanimité`, adoptedTitle: n => `${n} adoptés (pas à l'unanimité)`, rejectedTitle: n => `${n} rejetés`,
    unanimous: n => `${n} à l'unanimité`, majority: n => `${n} à la majorité`, rejected: n => `${n} rejetés`,
    involved: 'a pris part au débat', notInvolved: "n'a pas pris part", notInvolvedHint: "n'a pas pris part - cliquez pour les détails",
    speakers: 'Orateurs dans ce débat :',
    noSpeakers: 'Le texte mentionne ce parti sans nommer d’orateur.',
    mentioned: 'mentionné', unmentioned: 'non mentionné', unmentionedHint: 'non mentionné - cliquez pour les détails',
    signatories: 'Signataires de l’amendement :',
    noSignatories: 'L’amendement ne nomme aucun signataire pour ce parti.',
    absentFromAmendment: 'Ce parti n’est pas mentionné dans l’amendement.',
    notMentioned: "Ce parti n'est pas mentionné dans le rapport de cette réunion de commission."
  },
  de: {
    seats: n => `${n} Sitze`, seatsInChamber: n => `${n} Sitze in der Kammer`,
    results: n => `Abstimmungsergebnisse (${n} ${n === 1 ? 'Abstimmung' : 'Abstimmungen'})`,
    unanimousTitle: n => `${n} einstimmig angenommen`, adoptedTitle: n => `${n} angenommen (nicht einstimmig)`, rejectedTitle: n => `${n} abgelehnt`,
    unanimous: n => `${n} einstimmig`, majority: n => `${n} mit Mehrheit`, rejected: n => `${n} abgelehnt`,
    involved: 'an der Debatte beteiligt', notInvolved: 'nicht beteiligt', notInvolvedHint: 'nicht beteiligt - für Details klicken',
    speakers: 'Redner in dieser Debatte:',
    noSpeakers: 'Der Text erwähnt diese Partei, nennt aber keinen Redner.',
    mentioned: 'genannt', unmentioned: 'nicht genannt', unmentionedHint: 'nicht genannt - für Details klicken',
    signatories: 'Unterzeichnende des Änderungsantrags:',
    noSignatories: 'Der Änderungsantrag nennt keine unterzeichnende Person dieser Partei.',
    absentFromAmendment: 'Diese Partei wird im Änderungsantrag nicht genannt.',
    notMentioned: 'Diese Partei wird im Bericht dieser Ausschusssitzung nicht erwähnt.'
  },
  en: {
    seats: n => `${n} seats`, seatsInChamber: n => `${n} seats in the Chamber`,
    results: n => `Vote results (${n} ${n === 1 ? 'vote' : 'votes'})`,
    unanimousTitle: n => `${n} adopted unanimously`, adoptedTitle: n => `${n} adopted (not unanimously)`, rejectedTitle: n => `${n} rejected`,
    unanimous: n => `${n} unanimous`, majority: n => `${n} by majority`, rejected: n => `${n} rejected`,
    involved: 'took part in the debate', notInvolved: 'did not take part', notInvolvedHint: 'did not take part - click for details',
    speakers: 'Speakers in this debate:',
    noSpeakers: 'The text mentions this party without naming a speaker.',
    mentioned: 'mentioned', unmentioned: 'not mentioned', unmentionedHint: 'not mentioned - click for details',
    signatories: 'Amendment signatories:',
    noSignatories: 'The amendment names no signatory for this party.',
    absentFromAmendment: 'This party is not mentioned in the amendment.',
    notMentioned: 'This party is not mentioned in the report of this committee meeting.'
  }
}

export function hemicycleText (lang, amendment = false) {
  const code = String(lang || '').toLowerCase().split(/[-_]/)[0]
  const text = HEMICYCLE_TEXT[code] || HEMICYCLE_TEXT.nl
  if (!amendment) return text
  return { ...text, involved: text.mentioned, notInvolved: text.unmentioned, notInvolvedHint: text.unmentionedHint,
    speakers: text.signatories, noSpeakers: text.noSignatories, notMentioned: text.absentFromAmendment }
}

export default class extends Controller {
  static values = {
    parties:  Array,
    members:  Array,
    amendment: Boolean,
    votes:    { type: Array, default: [] },
    result:   { type: String, default: '' }
  }

  connect() {
    // The interface language: the page's own lang, not a document's (the card may sit beside the document's text).
    this.text = hemicycleText(document.documentElement.lang, this.amendmentValue)
    this.selectedParty = null
    this.groups = {}
    this.render()
  }

  render() {
    const parties = this.partiesValue
    if (!parties || parties.length === 0) return

    const totalSeats = parties.reduce((s, p) => s + p.seats, 0)

    // Root layout
    const root = document.createElement("div")
    root.className = "flex flex-col items-center gap-3"

    /* ────── SVG hemicycle ────── */
    const W = 440, H = 240, cx = W / 2, cy = H - 10
    const svg = this._ns("svg")
    svg.setAttribute("viewBox", `0 0 ${W} ${H}`)
    svg.setAttribute("class", "w-full max-w-md mx-auto")
    svg.style.overflow = "visible"

    const seats = hemicycleSeats(totalSeats, cx, cy)
    if (!seats.length) return
    // Clip the pointer targets to the seating band, keeping the centre,
    // baseline and space around the chart free for background clicks.
    const outer = Math.max(...seats.map(s => s.radius)) + 8
    const inner = Math.min(...seats.map(s => s.radius)) - 8
    const seatLayer = this._ns("g")
    seatLayer.style.clipPath = `path("M ${cx-outer} ${cy} a ${outer} ${outer} 0 0 1 ${2*outer} 0 H ${cx+inner} a ${inner} ${inner} 0 0 0 ${-2*inner} 0 Z")`
    svg.appendChild(seatLayer)

    // Sort parties left→right (political spectrum)
    const ORDER = {
      'PVDA-PTB':0,'PTB':0,'PVDA':0,'PS':1,'Vooruit':2,'sp.a':2,
      'Ecolo':3,'Groen':4,'Ecolo-Groen':3.5,'cdH':5,'DéFI':5.5,'LE':5.5,
      'CD&V':6,'Open Vld':7,'MR':8,'N-VA':9,'VB':10
    }
    const sorted = [...parties].sort((a, b) => (ORDER[a.party] ?? 5) - (ORDER[b.party] ?? 5))

    // Assign seats to parties
    let idx = 0
    this.groups = {}
    sorted.forEach(p => {
      this.groups[p.party] = []
      const group = this._ns("g")
      group.setAttribute("data-party", p.party)
      group.style.cursor = "pointer"
      const title = this._ns("title")
      title.textContent = `${p.party} (${this.text.seats(p.seats)})`
      group.appendChild(title)
      seatLayer.appendChild(group)
      for (let i = 0; i < p.seats && idx < seats.length; i++, idx++) {
        const s = seats[idx]
        const hit = this._ns("polygon")
        hit.setAttribute("points", seatHitPolygon(s, seats).map(([x, y]) => `${x},${y}`).join(" "))
        hit.setAttribute("fill", "transparent")
        group.appendChild(hit)
        const c = this._ns("circle")
        c.setAttribute("cx", s.x)
        c.setAttribute("cy", s.y)
        c.setAttribute("r", "5")
        c.setAttribute("data-party", p.party)
        this._styleSeat(c, p, false)
        c.style.transition = "all .2s"
        this.groups[p.party].push(c)
        group.appendChild(c)
      }
    })

    // Click handler
    svg.addEventListener("click", e => {
      const t = e.target.closest("[data-party]")
      const p = t ? t.getAttribute("data-party") : null
      p ? this._selectParty(p) : this._clearSelection()
    })

    for (const group of seatLayer.children) {
      group.addEventListener("mouseenter", () => {
        if (!this.selectedParty) this._hoverParty(group.dataset.party)
      })
      group.addEventListener("mouseleave", () => {
        if (!this.selectedParty) this._clearHover()
      })
    }

    // Center label
    const lbl = this._ns("text")
    lbl.setAttribute("x", cx); lbl.setAttribute("y", cy - 5)
    lbl.setAttribute("text-anchor", "middle")
    lbl.setAttribute("fill", "currentColor")
    lbl.setAttribute("class", "text-gray-400 dark:text-gray-300/50")
    lbl.setAttribute("font-size", "12"); lbl.setAttribute("font-weight", "600")
    lbl.textContent = this.text.seats(totalSeats)
    svg.appendChild(lbl)
    root.appendChild(svg)

    /* ────── Compact legend ────── */
    const leg = document.createElement("div")
    leg.className = "flex flex-wrap justify-center gap-x-3 gap-y-1 text-[11px]"
    sorted.forEach(p => {
      const b = document.createElement("button")
      b.className = `inline-flex items-center gap-1 px-1.5 py-0.5 rounded transition-all hover:bg-gray-100 dark:hover:bg-gray-800/60 ${p.involved ? '' : 'opacity-30'}`
      b.setAttribute("data-legend-party", p.party)
      b.innerHTML = `<span class="w-2 h-2 rounded-full shrink-0" style="background:${p.color}"></span>`
                   + `<span class="text-gray-600 dark:text-gray-300/80 font-medium">${p.party}</span>`
                   + `<span class="text-gray-400 dark:text-gray-300/40">${p.seats}</span>`
      b.addEventListener("click", () => this._selectParty(p.party))
      leg.appendChild(b)
    })
    root.appendChild(leg)

    /* ────── Vote result summary bar ────── */
    const votes = this.votesValue
    if (votes && votes.length) {
      const bar = document.createElement("div")
      bar.className = "w-full max-w-md"

      // Count vote types
      let unanimous = 0, adopted = 0, rejected = 0
      votes.forEach(v => {
        const r = (v.result || '').toLowerCase()
        if (r.includes("eenparig") || r.includes("unanim"))  unanimous++
        else if (r.includes("aangenomen") || r.includes("adopté")) adopted++
        else if (r.includes("verworpen") || r.includes("rejeté")) rejected++
      })
      const total = votes.length

      // Visual bar
      bar.innerHTML = `
        <div class="text-[10px] text-gray-500 dark:text-gray-300/50 mb-1 text-center font-medium">
          ${this.text.results(total)}
        </div>
        <div class="flex h-2.5 rounded-full overflow-hidden bg-gray-200 dark:bg-gray-900/60">
          ${unanimous ? `<div class="bg-emerald-500" style="width:${unanimous/total*100}%" title="${this.text.unanimousTitle(unanimous)}"></div>` : ''}
          ${adopted  ? `<div class="bg-amber-400" style="width:${adopted/total*100}%" title="${this.text.adoptedTitle(adopted)}"></div>` : ''}
          ${rejected ? `<div class="bg-red-500" style="width:${rejected/total*100}%" title="${this.text.rejectedTitle(rejected)}"></div>` : ''}
        </div>
        <div class="flex justify-center gap-3 mt-1 text-[10px] text-gray-400 dark:text-gray-300/40">
          ${unanimous ? `<span class="flex items-center gap-0.5"><span class="w-1.5 h-1.5 rounded-full bg-emerald-500"></span> ${this.text.unanimous(unanimous)}</span>` : ''}
          ${adopted  ? `<span class="flex items-center gap-0.5"><span class="w-1.5 h-1.5 rounded-full bg-amber-400"></span> ${this.text.majority(adopted)}</span>` : ''}
          ${rejected ? `<span class="flex items-center gap-0.5"><span class="w-1.5 h-1.5 rounded-full bg-red-500"></span> ${this.text.rejected(rejected)}</span>` : ''}
        </div>`
      root.appendChild(bar)
    }

    /* ────── Instruction text ────── */
    const hint = document.createElement("p")
    hint.className = "text-[10px] text-gray-400 dark:text-gray-300/40 text-center"
    hint.setAttribute("data-hemicycle-hint", "")
    hint.innerHTML = `<span class="inline-block w-1.5 h-1.5 rounded-full bg-emerald-500 mr-0.5"></span>`
      + ` ${this.text.involved} &nbsp;`
      + `<span class="inline-block w-1.5 h-1.5 rounded-full bg-gray-500 opacity-30 mr-0.5"></span>`
      + ` ${this.text.notInvolvedHint}`
    root.appendChild(hint)

    /* ────── Detail panel (hidden) ────── */
    const dp = document.createElement("div")
    dp.className = "hidden mt-1 w-full"
    dp.id = "hemicycle-detail"
    root.appendChild(dp)
    this.detailPanel = dp

    this.element.appendChild(root)
    this.svg = svg
    this.partiesData = parties
  }

  /* ── Selection ── */
  _selectParty(party) {
    if (this.selectedParty === party) { this._clearSelection(); return }
    this.selectedParty = party
    const pd = this.partiesData.find(p => p.party === party)

    // Highlight SVG
    Object.entries(this.groups).forEach(([p, circles]) => {
      const d = this.partiesData.find(pp => pp.party === p)
      circles.forEach(c => {
        if (p === party) {
          c.setAttribute("r", "6.5")
          c.setAttribute("opacity", "1")
          c.setAttribute("stroke", "#fff")
          c.setAttribute("stroke-width", "2")
        } else {
          c.setAttribute("r", "5")
          c.setAttribute("opacity", "0.12")
          this._styleSeat(c, d, true)
        }
      })
    })

    // Highlight legend
    this.element.querySelectorAll("[data-legend-party]").forEach(b => {
      if (b.dataset.legendParty === party) {
        b.style.opacity = "1"
        b.classList.add("ring-1","ring-white/40","bg-gray-100","dark:bg-gray-900/60")
      } else {
        b.style.opacity = "0.2"
        b.classList.remove("ring-1","ring-white/40","bg-gray-100","dark:bg-gray-900/60")
      }
    })

    // Detail panel
    const affiliations = (pd.affiliations || [party]).map(name => name.toLowerCase())
    const members = this.membersValue.filter(member => affiliations.includes(member.party?.toLowerCase()))
    let html = `<div class="bg-gray-50 dark:bg-gray-900/40 rounded-lg p-3 border border-gray-200 dark:border-gray-700">`
    html += `<div class="flex items-center gap-2 mb-1.5 flex-wrap">`
    html += `<span class="w-3 h-3 rounded-full shrink-0" style="background:${pd?.color||'#888'}"></span>`
    html += `<span class="font-semibold text-sm text-gray-900 dark:text-white">${party}</span>`
    html += `<span class="text-xs text-gray-500 dark:text-gray-300/60">${this.text.seatsInChamber(pd?.seats || '?')}</span>`
    if (pd?.involved) {
      html += `<span class="text-[10px] px-1.5 py-0.5 rounded-full bg-emerald-100 dark:bg-emerald-900/30 text-emerald-700 dark:text-emerald-400 font-medium">${this.text.involved}</span>`
    } else {
      html += `<span class="text-[10px] px-1.5 py-0.5 rounded-full bg-gray-200 dark:bg-gray-700 text-gray-500 dark:text-gray-400 font-medium">${this.text.notInvolved}</span>`
    }
    html += `</div>`

    if (members.length > 0) {
      html += `<div class="text-xs text-gray-500 dark:text-gray-300/60 mb-1">${this.text.speakers}</div>`
      html += `<div class="flex flex-wrap gap-1" data-hemicycle-member-list></div>`
    } else if (pd?.involved) {
      html += `<div class="text-xs text-gray-400 dark:text-gray-300/40 italic">${this.text.noSpeakers}</div>`
    } else {
      html += `<div class="text-xs text-gray-400 dark:text-gray-300/40 italic">${this.text.notMentioned}</div>`
    }

    html += `</div>`
    this.detailPanel.innerHTML = html
    const list = this.detailPanel.querySelector("[data-hemicycle-member-list]")
    members.forEach(member => {
      const badge = document.createElement("span")
      badge.className = "inline-flex items-center px-2 py-0.5 rounded text-xs bg-white dark:bg-gray-800/60 text-gray-700 dark:text-gray-300 border border-gray-200 dark:border-gray-600"
      badge.textContent = member.name
      list.appendChild(badge)
    })
    this.detailPanel.classList.remove("hidden")
  }

  _clearSelection() {
    this.selectedParty = null
    Object.entries(this.groups).forEach(([p, circles]) => {
      const d = this.partiesData.find(pp => pp.party === p)
      circles.forEach(c => { c.setAttribute("r","5"); this._styleSeat(c, d, false) })
    })
    this.element.querySelectorAll("[data-legend-party]").forEach(b => {
      const d = this.partiesData.find(pp => pp.party === b.dataset.legendParty)
      b.style.opacity = d?.involved ? "1" : ""
      b.classList.remove("ring-1","ring-white/40","bg-gray-100","dark:bg-gray-900/60")
      if (!d?.involved) b.classList.add("opacity-30")
    })
    this.detailPanel.classList.add("hidden")
  }

  /* ── Helpers ── */
  _styleSeat(el, party, dimmed) {
    if (!party) return
    const inv = party.involved
    el.setAttribute("fill", inv ? party.color : this._desat(party.color))
    el.setAttribute("stroke", inv ? party.color : "#555")
    el.setAttribute("stroke-width", inv ? "1.5" : "0.5")
    el.setAttribute("opacity", dimmed ? "0.12" : (inv ? "1" : "0.25"))
  }

  /* ── Hover (non-sticky highlight) ── */
  _hoverParty(party) {
    Object.entries(this.groups).forEach(([p, circles]) => {
      const d = this.partiesData.find(pp => pp.party === p)
      circles.forEach(c => {
        if (p === party) {
          c.setAttribute("r", "6")
          c.setAttribute("opacity", "1")
          c.setAttribute("stroke", "#fff")
          c.setAttribute("stroke-width", "1.5")
        } else {
          c.setAttribute("r", "5")
          c.setAttribute("opacity", "0.2")
          this._styleSeat(c, d, true)
        }
      })
    })
  }

  _clearHover() {
    Object.entries(this.groups).forEach(([p, circles]) => {
      const d = this.partiesData.find(pp => pp.party === p)
      circles.forEach(c => { c.setAttribute("r", "5"); this._styleSeat(c, d, false) })
    })
  }

  _ns(tag)  { return document.createElementNS("http://www.w3.org/2000/svg", tag) }
  _desat(h) {
    if (!h || h.length < 7) return "#888"
    const [r,g,b] = [1,3,5].map(i => parseInt(h.slice(i,i+2),16))
    const gr = Math.round(r*.299+g*.587+b*.114)
    return '#'+[r,g,b].map(c=>Math.round(c*.3+gr*.7).toString(16).padStart(2,'0')).join('')
  }
}
