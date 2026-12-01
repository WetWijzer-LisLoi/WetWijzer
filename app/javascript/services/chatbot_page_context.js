// The judgment or parliamentary document of the page the reader asks from (Sol 2026-11-30 04:01:06Z: launched from a
// judgment or a parliamentary record, the chat offered a prompt about "dit arrest" / "dit document", but the request
// carried only a law page's NUMAC). Read from the page's chatbot-context meta for the ask payload's page_context
// (buildAskPayload): the kind, the page's exact reference and the language of the text shown. Only the shapes the
// server accepts leave the browser (LegalChatbot::ViewedDocument); anything else sends nothing. A law page keeps its
// own field (law_numac).
// Pinned by test/javascript/chatbot_page_context_test.mjs.

// The key of a judgment page, /jurisprudence/<key>: a Belgian ECLI, a Council of State advisory opinion or a key of the
// historical Cassation collections.
const CASE_REFERENCE = /^(?:ECLI:BE:[A-Z0-9]{2,12}:\d{4}:[A-Z0-9.:]{1,40}|RVSADV:\d{1,7}(?:\.\d{1,7})*:(?:NL|FR)|(?:ARRCASS|PAS):\d{4}:\d{8}\.\d{1,3})$/
// The row id of a parliamentary page, /parliamentary_work/<id>: one language version of one document.
const ROW_ID = /^[1-9]\d{0,9}$/
const LANGUAGES = ['nl', 'fr', 'de']

export function pageContextFrom(meta) {
  const data = meta?.dataset
  if (!data) return null
  const { contextType: kind, contextReference: reference, contextLanguage: language } = data
  if (typeof reference !== 'string' || !LANGUAGES.includes(language)) return null
  if (kind === 'jurisprudence' && CASE_REFERENCE.test(reference)) return { kind, reference, language }
  if (kind === 'parliamentary' && ROW_ID.test(reference)) return { kind, reference, language }
  return null
}
