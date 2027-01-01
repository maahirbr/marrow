'use strict';
/* Stands in for the plugin behind the window on the website: the ? help is on, and New phrase shows the next recorded one.
 * It loads before window.js, whose names it uses once everything is there. */
let phraseAt = 0;
function showPhrase() {
  const [v, s] = JSON.parse(JSON.stringify(PHRASES[phraseAt % PHRASES.length]));
  marrow.view(v);
  marrow.tick({ ...s, seen: true, pos: -1, msg: '', pal: S.pal || 0 });
}
Object.defineProperty(window, 'webkit', { value: { messageHandlers: { marrow: { postMessage(m) {
  if (m.t === 'pal' && parent !== window) parent.look(m.v);
  if (m.t === 'do' && (m.what === NEW_PHRASE || m.what === NEW_SOUNDS)) { phraseAt++; showPhrase(); }
} } } } });
/* The page's own colour switch. */
window.look = i => { S.pal = i; render(); };
addEventListener('load', () => {
  help = true;
  showPhrase();
  if (parent !== window && parent.looks) S.pal = parent.looks.at;
  render();
  canvas.style.touchAction = 'pan-x pan-y';
});
/* The wheel scrolls the page, not a knob. */
addEventListener('wheel', e => e.stopImmediatePropagation(), { capture: true, passive: true });
/* A finger has no hover, so a tap points. */
addEventListener('pointerdown', e => { if (e.pointerType !== 'mouse') { const b = find(e); hot = b ? b.id : null; touch(); } }, true);
