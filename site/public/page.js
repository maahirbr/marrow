'use strict';
/* The three looks of Marrow's window, for the page and the window on it together. Either one can switch them. */
const looks = window.looks = { at: 0 };
const buttons = [...document.querySelectorAll('.looks button')], frame = document.querySelector('iframe');
window.look = i => {
  looks.at = i;
  document.documentElement.dataset.look = i;
  buttons.forEach((b, k) => b.setAttribute('aria-pressed', k === i));
  const inside = frame.contentWindow;
  if (inside && inside.look) inside.look(i);
};
buttons.forEach((b, i) => { b.onclick = () => window.look(i); });
