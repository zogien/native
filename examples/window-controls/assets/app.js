// A page-drawn title bar: the buttons call the app's window commands, and
// the maximize button follows the window's own state, whoever changed it.
const stateText = document.querySelector('#state');
const maximizeButton = document.querySelector('#maximize');
const errorText = document.querySelector('#error');
let maximized = false;

function render(value) {
  maximized = value;
  stateText.textContent = 'Maximized: ' + value;
  maximizeButton.textContent = value ? 'Restore' : 'Maximize';
}

function control(name, ...args) {
  window.zero.windows[name](...args).catch(error => {
    errorText.textContent = 'Error: ' + error.message;
  });
}

document.querySelector('#minimize').onclick = () => control('minimize');
maximizeButton.onclick = () => control(maximized ? 'unmaximize' : 'maximize');
document.querySelector('#close').onclick = () => control('requestClose');
document.querySelector('#reload').onclick = () => location.reload();
let count = 0;
document.querySelector('#counter').onclick = event => {
  event.currentTarget.textContent = 'Clicks: ' + (++count);
};
const showPalette = document.querySelector('#show-palette');
if (showPalette) showPalette.onclick = () => control('focus', 'palette');

window.zero.on('window:state', detail => render(detail.maximized));
window.zero.on('fixture:closed', detail => {
  const closed = document.querySelector('#closed');
  if (closed) closed.textContent = 'Closed: ' + detail.label;
});

// The WebView list is scoped to this window, even when several windows
// load the same page. Use its window ID to read the state after a reload.
Promise.all([window.zero.webviews.list(), window.zero.windows.list()]).then(([views, windows]) => {
  const own = windows.find(window => window.id === views[0].windowId);
  render(own ? own.maximized : false);
}, error => {
  errorText.textContent = 'Error: ' + error.message;
});
