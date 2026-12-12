// [FIX-261111-14] KaTeX options and the failure test for katex-render.html.
// A separate file so MinisTests/Standalone/KaTeXMacroCases.js runs exactly
// this code under node against the bundled katex.min.js + mhchem.min.js; the
// page and the test cannot drift apart. GH OpenMinis/OpenMinis#558.
(function (root) {
  'use strict';

  // KaTeX draws a command it does not know (\unicode, \foo) or does not
  // trust (\href to javascript:) as its name in errorColor and typesets the
  // rest, without .katex-error. A colour of our own, not the default #cc0000,
  // so a formula that writes \textcolor{#cc0000} is not taken for one.
  var ERROR_COLOR = '#cc0001';

  // Formulas are model output. Only \href and \url to http(s) are trusted, so
  // a link shows its text (KaTeX parses the URL in its own url mode, so `%`,
  // `#` and `_` in it are fine). The page is an offscreen snapshot: nothing
  // can be clicked or navigated. \includegraphics and the rest stay refused.
  function trust(context) {
    return (context.command === '\\href' || context.command === '\\url') &&
      (context.protocol === 'http' || context.protocol === 'https');
  }

  // \bbox[style]{x}: drop the optional style group and leave {x} as a plain
  // group, so x is typeset.
  function bboxMacro(context) {
    if (context.future().text === '[') {
      context.popToken();
      for (var depth = 0; ;) {
        var token = context.popToken();
        if (token.text === 'EOF') break;
        if (token.text === '[') depth++;
        if (token.text === ']') {
          if (depth === 0) break;
          depth--;
        }
      }
    }
    return '';
  }

  // A new object on every call: KaTeX writes a formula's \gdef back into the
  // macros it was given, which would leak into every later formula.
  function macros(displayMode) {
    var m = {
      // \fbox takes text-mode content (\fbox{x^2} is a parse error); models
      // write \framebox{x^2} as math, which is what \boxed takes.
      '\\framebox': '\\boxed',
      '\\bbox': bboxMacro
    };
    if (!displayMode) {
      // KaTeX accepts \tag only in display math. Inline, the number follows
      // the formula; display math keeps KaTeX's own right-aligned tag.
      m['\\tag'] = '\\@ifstar\\minis@tagstar\\minis@tag';
      m['\\minis@tag'] = '\\quad(#1)';
      m['\\minis@tagstar'] = '\\quad #1';
    }
    return m;
  }

  function options(displayMode) {
    return {
      displayMode: displayMode,
      throwOnError: false,
      strict: false,
      trust: trust,
      macros: macros(displayMode),
      errorColor: ERROR_COLOR,
      output: 'html'
    };
  }

  // A formula KaTeX cannot draw as written: a parse error (the source in
  // red) or a red command name in an otherwise typeset formula. The caller's
  // text version reads better, so the page reports a failure.
  function failed(html) {
    return html.indexOf('class="katex-error"') >= 0 ||
      html.indexOf('color:' + ERROR_COLOR) >= 0;
  }

  var api = { options: options, failed: failed, errorColor: ERROR_COLOR };
  root.minisKatex = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})(typeof window !== 'undefined' ? window : globalThis);
