package com.openminis.app.browser

/**
 * [FIX-261108-06 Android] The user script that keeps an agent tab nobody is
 * looking at from playing media. iOS counterpart: the agent-tab user script
 * switched by `window.__minisMediaSet(token, bool)` in BrowserUseManager.swift
 * (89b8a17f7).
 *
 * The agent's clicks and typing run through page JS, so today they are not a
 * trusted user gesture and `mediaPlaybackRequiresUserGesture` already stops
 * audible autoplay. This script is the second layer, so a later switch to
 * native input events (which WOULD count as gestures) cannot bring back a
 * video playing, and making noise, in a tab no one can see.
 *
 * While headless (an agent tab starts so unless someone is watching it):
 *  - `HTMLMediaElement.play()` resolves without playing and never throws;
 *  - every `<video>` / `<audio>` is paused, muted and loses `autoplay`, also
 *    elements added later (MutationObserver) and any element that starts
 *    playing anyway (capture-phase `play` listener);
 *  - `requestFullscreen` / `webkitRequestFullscreen` / `webkitEnterFullscreen`
 *    are no-ops (a resolved Promise where the API returns one).
 * When the tab becomes visible the elements this script muted are unmuted;
 * nothing is started again - the user presses play.
 *
 * The switch takes a per-tab random token, so a page cannot call it to lift
 * the block itself. The top frame forwards the state to child frames with
 * postMessage (token included); a child frame asks the top for the current
 * state when it loads, so an iframe added while the user watches is not
 * stuck headless.
 */
internal object HeadlessMediaScript {

    /**
     * The document-start script for one tab, keyed by [token]. [initialHeadless]
     * is the state a page starts in: the manager re-registers the script when
     * someone starts or stops watching, so a page the user is looking at as it
     * loads keeps its normal autoplay rules.
     */
    fun script(token: String, initialHeadless: Boolean): String {
        val t = jsString(token)
        return """
(function () {
  if (window.__minisMediaInstalled) return;
  window.__minisMediaInstalled = true;
  var TOKEN = $t;
  var headless = $initialHeadless;
  var MUTED_MARK = 'minisHeadlessMuted';
  function quiet(el) {
    try {
      if (!el || !(el instanceof HTMLMediaElement)) return;
      if (!el.muted) { el.muted = true; el.dataset[MUTED_MARK] = '1'; }
      el.autoplay = false;
      if (!el.paused) el.pause();
    } catch (e) {}
  }
  function quietAll(root) {
    try {
      var list = (root || document).querySelectorAll('video, audio');
      for (var i = 0; i < list.length; i++) quiet(list[i]);
    } catch (e) {}
  }
  function wake() {
    try {
      var list = document.querySelectorAll('video, audio');
      for (var i = 0; i < list.length; i++) {
        var el = list[i];
        if (el.dataset[MUTED_MARK]) { delete el.dataset[MUTED_MARK]; el.muted = false; }
      }
    } catch (e) {}
  }
  var proto = HTMLMediaElement.prototype;
  var realPlay = proto.play;
  proto.play = function () {
    if (headless) { quiet(this); return Promise.resolve(); }
    return realPlay.apply(this, arguments);
  };
  function blockFullscreen(owner, name, returnsPromise) {
    if (!owner || typeof owner[name] !== 'function') return;
    var real = owner[name];
    owner[name] = function () {
      if (headless) return returnsPromise ? Promise.resolve() : undefined;
      return real.apply(this, arguments);
    };
  }
  blockFullscreen(Element.prototype, 'requestFullscreen', true);
  blockFullscreen(Element.prototype, 'webkitRequestFullscreen', false);
  blockFullscreen(Element.prototype, 'webkitRequestFullScreen', false);
  blockFullscreen(proto, 'webkitEnterFullscreen', false);
  blockFullscreen(proto, 'webkitEnterFullScreen', false);
  document.addEventListener('play', function (e) { if (headless) quiet(e.target); }, true);
  try {
    new MutationObserver(function (records) {
      if (!headless) return;
      for (var i = 0; i < records.length; i++) {
        var added = records[i].addedNodes;
        for (var j = 0; j < added.length; j++) {
          var n = added[j];
          if (n instanceof HTMLMediaElement) quiet(n);
          else if (n.querySelectorAll) quietAll(n);
        }
      }
    }).observe(document, { childList: true, subtree: true });
  } catch (e) {}
  function forward(value) {
    try {
      for (var i = 0; i < window.frames.length; i++) {
        window.frames[i].postMessage({ __minisMedia: TOKEN, headless: value }, '*');
      }
    } catch (e) {}
  }
  function apply(value) {
    headless = !!value;
    if (headless) quietAll(document); else wake();
    forward(headless);
  }
  window.addEventListener('message', function (e) {
    var d = e.data;
    if (!d || d.__minisMedia !== TOKEN) return;
    if (d.ask === true) {
      if (window === window.top && e.source) {
        try { e.source.postMessage({ __minisMedia: TOKEN, headless: headless }, '*'); } catch (x) {}
      }
      return;
    }
    if (window !== window.top) apply(d.headless);
  });
  if (window === window.top) {
    Object.defineProperty(window, '__minisMediaSet', {
      value: function (token, value) { if (token === TOKEN) apply(value); },
      configurable: false, writable: false, enumerable: false,
    });
  } else {
    try { window.top.postMessage({ __minisMedia: TOKEN, ask: true }, '*'); } catch (e) {}
  }
  quietAll(document);
  document.addEventListener('DOMContentLoaded', function () { if (headless) quietAll(document); });
})();
""".trimIndent()
    }

    /** Switches the top frame of a tab (and, through it, its child frames). */
    fun setHeadless(token: String, headless: Boolean): String =
        "window.__minisMediaSet && window.__minisMediaSet(${jsString(token)}, $headless);"

    private fun jsString(value: String): String =
        "'" + value.replace("\\", "\\\\").replace("'", "\\'") + "'"
}
