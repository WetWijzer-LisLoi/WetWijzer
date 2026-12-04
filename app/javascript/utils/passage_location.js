// Only an indented source break (or a real paragraph element) starts a new
// paragraph. Line wrapping, including an unindented Justel <br>, does not.
const DUTCH_ORDINALS = ["eerste", "tweede", "derde", "vierde", "vijfde", "zesde", "zevende", "achtste", "negende", "tiende"]

function paragraphLabel(n, lang) {
  if (lang === "fr") return n === 1 ? "alinéa 1er" : `alinéa ${n}`
  if (lang === "de") return `Absatz ${n}`
  return `${DUTCH_ORDINALS[n - 1] || `${n}e`} lid`
}

function dashLabel(n, lang) {
  if (lang === "fr") return `tiret ${n}`
  if (lang === "de") return `Spiegelstrich ${n}`
  return `${DUTCH_ORDINALS[n - 1] || `${n}e`} streepje`
}

export function passageLabels(lines, article, lang) {
  let section = { label: "", paragraphs: 0 }
  let paragraph = 0
  let point = ""
  let letter = ""
  let dash = 0
  let listHeading = ""
  let leadIn = ""
  let certain = true
  let previous
  // Justel also uses short numbered headings for named subdivisions, e.g.
  // "1. Zendingen in omslag" and "2. Zendingen in de vorm van een briefkaart".
  // Require consecutive sibling headings before inheriting one on later lines.
  const headings = new Map()
  let lastHeading
  lines.forEach((line, i) => {
    const text = line.text.trim()
    if (line.uncertain || /^§/u.test(text)) lastHeading = null
    const match = /^(\d+)\.\s+\p{Lu}[^:;.!?]{0,80}$/u.exec(text)
    if (!match) return
    const number = Number(match[1])
    if (lastHeading && number === lastHeading.number + 1) {
      headings.set(lastHeading.i, lastHeading.text)
      headings.set(i, text)
    }
    lastHeading = { number, text, i }
  })
  const locations = lines.map((line, i) => {
    // Justel sometimes encloses amended words in numbered editorial brackets.
    const text = line.text.trim().replace(/^(?:\[\d+\s+)+/u, "")
    const heading = text.match(/^§\s*(\d+(?:er|bis|ter|quater|quinquies|\/\d+)?)\s*\.(?=\s|$)/iu)
    const numbered = text.match(/^(\d+(?:°|º|\.(?!\d)|\)))\s+/u)
    const alpha = text.match(/^([a-z]\))\s+/iu)
    const isDash = /^[-–—]\s/u.test(text)
    if (line.uncertain) {
      certain = false
      point = letter = ""
      listHeading = leadIn = ""
      dash = 0
    }
    if (heading) {
      section = { label: `§ ${heading[1]}`, paragraphs: 0 }
      paragraph = text.slice(heading[0].length).trim() ? 1 : 0
      certain = true
      point = letter = ""
      listHeading = leadIn = ""
      dash = 0
    } else if (headings.has(i)) {
      listHeading = headings.get(i)
      point = letter = leadIn = ""
      dash = 0
    } else if (numbered) {
      point = numbered[1]
      letter = leadIn = ""
      dash = 0
    } else if (alpha) {
      letter = alpha[1]
      leadIn = ""
      dash = 0
    } else if (isDash) {
      dash++
    } else if (!line.paragraphStart && !line.uncertain && previous && (paragraph || point || letter || listHeading)) {
      return previous
    } else {
      // An unnumbered continuation after a numbered point has ambiguous
      // nesting. Keep only the certain article/section until a new § starts.
      if (point || letter) certain = false
      point = letter = ""
      dash = 0
      if (listHeading) {
        leadIn = text.endsWith(":") ? text.slice(0, -1).trimEnd() : ""
      } else {
        paragraph++
      }
    }
    const knownParagraph = !listHeading && certain && paragraph > 0
    if (knownParagraph) section.paragraphs = Math.max(section.paragraphs, paragraph)
    const parts = [listHeading, point, letter]
    if (dash && listHeading && leadIn) {
      const excerpt = leadIn.length > 58 ? leadIn.slice(0, 58).replace(/\s+\S*$/u, "") + "…" : leadIn
      parts.push(`«${excerpt}»`)
    }
    if (dash && (point || letter || knownParagraph || leadIn)) parts.push(dashLabel(dash, lang))
    previous = { section, paragraph: knownParagraph ? paragraph : 0, parts }
    return previous
  })
  // Only print an inferred paragraph number when this very edition contains
  // another confirmed paragraph under the same article or explicit §.
  return locations.map(({ section, paragraph, parts }) => [
    article, section.label, paragraph && section.paragraphs > 1 && paragraphLabel(paragraph, lang), ...parts
  ].filter(Boolean).join(", "))
}

// Keep ranges over the original DOM. In particular, do not split amendment
// spans or replace links, text nodes, the article menu or selectable wording.
export function indexPassages(body, article, lang) {
  const lines = []
  let nodes = []
  let paragraphStart = true
  let uncertain = false
  function flush() {
    const text = nodes.map(node => node.data).join("")
    if (text.trim()) {
      lines.push({ text, nodes, paragraphStart, uncertain })
      uncertain = false
    }
    nodes = []
  }
  function visit(node) {
    if (node.nodeType === 3) { nodes.push(node); return }
    // An amendment can wrap just the printed section number, as in Art. 53bis.
    // Its editorial brackets are separate spans around the actual legal text.
    if (node.nodeType !== 1 || node.matches(".article-number,.ref-marker,.references-section,[hidden],sup")) return
    if (node.matches("br")) {
      flush()
      paragraphStart = node.nextElementSibling?.matches(".paragraph-indent") && node.nextSibling === node.nextElementSibling
      return
    }
    if (node.matches("table,ul,ol,blockquote,pre,.article-table-scroll")) {
      flush()
      uncertain = true
      return
    }
    const block = node.matches("p,div")
    if (block) { flush(); paragraphStart = true }
    for (const child of node.childNodes) visit(child)
    if (block) { flush(); paragraphStart = true }
  }
  for (const child of body.childNodes) visit(child)
  flush()
  const byNode = new WeakMap()
  const passages = []
  const labels = passageLabels(lines, article, lang)
  lines.forEach((line, i) => {
    let passage = passages.at(-1)
    if (!passage || passage.label !== labels[i] || line.paragraphStart || line.uncertain) {
      const range = body.ownerDocument.createRange()
      range.setStart(line.nodes[0], 0)
      passage = { label: labels[i], range }
      passages.push(passage)
    }
    const end = line.nodes.at(-1)
    passage.range.setEnd(end, end.length)
    for (const node of line.nodes) byNode.set(node, passage)
  })
  return { byNode, passages }
}
