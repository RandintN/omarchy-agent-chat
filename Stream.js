.pragma library

// Joins what a process writes into lines. Only what is new is searched for the
// line's end, so a long record costs no more per byte than a short one; the
// shell this runs in is shared. A line past `limit` is skipped, not fatal, and
// `onSkipped` hears of it once.
function lineReader(limit, onLine, onSkipped) {
  var parts = []
  var size = 0
  var skipping = false
  var told = false

  return function(chunk) {
    var from = 0
    while (from < chunk.length) {
      var end = chunk.indexOf("\n", from)
      var piece = chunk.slice(from, end === -1 ? chunk.length : end)
      from = end === -1 ? chunk.length : end + 1
      if (!skipping) {
        size += piece.length
        if (size > limit) {
          skipping = true
          parts = []
          if (!told && onSkipped) onSkipped()
          told = true
        } else parts.push(piece)
      }
      if (end === -1) return
      var line = skipping ? null : parts.join("")
      parts = []
      size = 0
      skipping = false
      if (line !== null) onLine(line)
    }
  }
}

// Markdown that loads nothing. Qt fetches the images of a Markdown text by
// itself, from any address and of any size, and a reply is not to be trusted
// with that. An invisible character after the "!" of an image leaves a link,
// and after the "<" of a tag leaves plain text. It goes in everywhere, code
// included, because guessing what Qt takes for code is what could go wrong;
// `plain` takes it out again when text is copied.
function inertMarkdown(text) {
  return String(text).replace(/!(?=\[)/g, "!\u2060").replace(/<(?=[A-Za-z\/!?])/g, "<\u2060")
}

function plain(text) {
  return String(text).replace(/([!<])\u2060/g, "$1").replace(/[\u2028\u2029]/g, "\n").replace(/\u00a0/g, " ")
}
