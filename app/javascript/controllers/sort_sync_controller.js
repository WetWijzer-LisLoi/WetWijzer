import { Controller } from '@hotwired/stimulus'

// On a sort chosen in the results menu (laws/_sort_dropdown): the Filters form's own sort select takes the same value.
// The menu reloads only the results frame, so the form outside it kept its old sort, showed it, and put it back on the
// next Search (Sol, on live 1.1.19, 15:37:23Z). The select offers every sort the menu does, relevance included
// (16:44:13Z); a value it does not offer leaves it as it is.
// 1.1.144 (Sol 2026-12-02 10:25:44Z, 14:42:42Z): a sort chosen here, or in the Filters select itself (chosen, on its
// change), is a chosen order, so the form's sort_origin=default marker (laws/_filter_section, the select's untouched
// start) is switched off and the next Search keeps that order as chosen, newest first included.
export default class extends Controller {
  apply (event) {
    const value = event.params.value
    if (!value) return
    document.querySelectorAll('select[name="sort"]').forEach(select => {
      if (Array.from(select.options).some(option => option.value === value)) select.value = value
    })
    this.chosen()
  }

  chosen () {
    document.querySelectorAll('input[name="sort_origin"]').forEach(input => { input.disabled = true })
  }
}
