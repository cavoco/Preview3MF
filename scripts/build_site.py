#!/usr/bin/env python3
"""Build the landing page in every language.

The page is written once, in site/template.html, with its text held in
site/i18n/<language>.json. English (en.json) is the source: change the wording there, add
the same keys to the other languages, and run this script. It writes docs/index.html for
English and docs/<language>/index.html for the rest, plus docs/sitemap.xml.

Further pages (PAGES below) each have their own template and their own folder of text under
site/i18n/. One is built in every language that has a file there, so a new page can start
in English alone. They can also use any of the main page's text.

A key a language hasn't translated falls back to English, and the script says so, so a
page is never published with a hole in it.

Usage: scripts/build_site.py [--check]
  --check   build nothing; exit 1 if docs/ is out of date or a translation is incomplete
"""
import html
import json
import re
import sys
from datetime import date
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SITE = ROOT / "site"
DOCS = ROOT / "docs"
BASE_URL = "https://cavoco.github.io/Preview3MF/"

# code: (folder under docs/, og:locale, name in its own language). English is the root.
LANGUAGES = {
    "en": ("", "en_US", "English"),
    "de": ("de", "de_DE", "Deutsch"),
    "es": ("es", "es_ES", "Español"),
    "fr": ("fr", "fr_FR", "Français"),
    "it": ("it", "it_IT", "Italiano"),
    "nl": ("nl", "nl_NL", "Nederlands"),
    "pt-BR": ("pt-br", "pt_BR", "Português (Brasil)"),
    "pt-PT": ("pt-pt", "pt_PT", "Português (Portugal)"),
    "fi": ("fi", "fi_FI", "Suomi"),
    "tr": ("tr", "tr_TR", "Türkçe"),
    "af": ("af", "af_ZA", "Afrikaans"),
    "ru": ("ru", "ru_RU", "Русский"),
    "zh-Hans": ("zh-hans", "zh_CN", "简体中文"),
}


# Pages beyond the main one: folder under each language, template in site/, text in
# site/i18n/<text>/<language>.json.
PAGES = {
    "gcode-viewer": {"folder": "gcode-viewer-mac", "template": "gcode-viewer.html", "text": "gcode-viewer"},
}


def page_languages(page):
    """The languages a page is written in, in the order of LANGUAGES."""
    if page is None:
        return list(LANGUAGES)
    folder = SITE / "i18n" / PAGES[page]["text"]
    return [code for code in LANGUAGES if (folder / (code + ".json")).exists()]


def path(code, page=None):
    """A page's folder under docs/, with a trailing slash unless it is the root."""
    parts = [part for part in (LANGUAGES[code][0], PAGES[page]["folder"] if page else "") if part]
    return "".join(part + "/" for part in parts)


def url(code, page=None):
    return BASE_URL + path(code, page)


def plain(markup):
    """Text for structured data: the markup's words, without its tags."""
    return html.unescape(re.sub(r"<[^>]+>", "", markup))


def faq_structured_data(template, strings):
    """The FAQPage block, made from the questions on the page so the two can't drift."""
    questions = []
    for match in re.finditer(
        r"<summary>\{\{(\w+)\}\}</summary>\s*<div class=\"answer\">(.*?)</div>", template, re.S
    ):
        answer = " ".join(plain(strings[key]) for key in re.findall(r"\{\{(\w+)\}\}", match.group(2)))
        questions.append(
            '      {\n        "@type": "Question",\n        "name": %s,\n'
            '        "acceptedAnswer": { "@type": "Answer", "text": %s }\n      }'
            % (json.dumps(plain(strings[match.group(1)]), ensure_ascii=False),
               json.dumps(answer, ensure_ascii=False))
        )
    return (
        '  <script type="application/ld+json">\n  {\n    "@context": "https://schema.org",\n'
        '    "@type": "FAQPage",\n    "mainEntity": [\n' + ",\n".join(questions) + "\n    ]\n  }\n  </script>"
    )


def switcher(current, page=None):
    codes = page_languages(page)
    if len(codes) < 2:
        return ""
    links = []
    for code in codes:
        name = LANGUAGES[code][2]
        if code == current:
            links.append("<strong>%s</strong>" % name)
        else:
            links.append('<a href="/Preview3MF/%s" hreflang="%s" lang="%s">%s</a>'
                         % (path(code, page), code, code, name))
    return '<p class="langs">%s</p>' % " ".join(links)


def hreflang(page=None):
    codes = page_languages(page)
    lines = ['  <link rel="alternate" hreflang="%s" href="%s">' % (code, url(code, page)) for code in codes]
    lines.append('  <link rel="alternate" hreflang="x-default" href="%s">' % url("en", page))
    return "\n".join(lines)


def read(name):
    return json.loads((SITE / "i18n" / name).read_text(encoding="utf-8"))


def translated(english, name, label, problems):
    """English text with a language's own laid over it, noting what that language lacks."""
    strings = dict(english)
    theirs = read(name)
    missing = [key for key in english if not theirs.get(key)]
    extra = [key for key in theirs if key not in english]
    if missing:
        problems.append("%s: %d untranslated, shown in English: %s" % (label, len(missing), ", ".join(missing)))
    if extra:
        problems.append("%s: keys English no longer has: %s" % (label, ", ".join(extra)))
    strings.update({key: value for key, value in theirs.items() if key in english and value})
    return strings


def text_for(code, page, problems):
    strings = read("en.json") if code == "en" else translated(read("en.json"), code + ".json", code, problems)
    for other, info in PAGES.items():
        # Every page's text is on hand, so the main page can word its links to the others.
        folder = info["text"]
        if code not in page_languages(other):
            continue
        english = read(folder + "/en.json")
        strings.update(english if code == "en" else
                       translated(english, "%s/%s.json" % (folder, code), "%s/%s" % (folder, code), problems))
    return strings


def link_to(code, page, strings, key):
    """A line linking to another page, where that page exists in this language."""
    if code not in page_languages(page):
        return ""
    return '\n      <p class="section-sub" style="margin: 28px auto 0"><a href="/Preview3MF/%s">%s</a></p>' % (
        path(code, page), strings[key])


def build(code, page, main_template, problems):
    template = main_template if page is None else (SITE / PAGES[page]["template"]).read_text(encoding="utf-8")
    strings = text_for(code, page, problems)
    out = template
    out = out.replace("{{FAQ_JSONLD}}", faq_structured_data(template, strings))
    out = out.replace("{{STYLE}}", re.search(r"  <style>.*?</style>", main_template, re.S).group(0))
    out = out.replace("{{HREFLANG}}", hreflang(page))
    out = out.replace("{{SWITCHER}}", switcher(code, page))
    out = out.replace("{{GCODE_LINK}}", link_to(code, "gcode-viewer", strings, "g_link_text"))
    out = re.sub(r"\{\{json:(\w+)\}\}", lambda m: json.dumps(strings[m.group(1)], ensure_ascii=False), out)
    out = re.sub(r"\{\{([a-z]\w*)\}\}", lambda m: strings[m.group(1)], out)
    out = out.replace("{{LANG}}", code)
    out = out.replace("{{OG_LOCALE}}", LANGUAGES[code][1])
    out = out.replace("{{CANONICAL}}", url(code, page))
    out = out.replace("{{HOME}}", "/Preview3MF/" + path(code))
    out = out.replace("{{ROOT}}", "../" * path(code, page).count("/"))
    return (DOCS / path(code, page) / "index.html"), out


def sitemap(lastmod):
    entries = []
    for page in [None] + list(PAGES):
        codes = page_languages(page)
        for code in codes:
            alternates = "".join(
                '\n    <xhtml:link rel="alternate" hreflang="%s" href="%s"/>' % (other, url(other, page))
                for other in codes
            )
            priority = "1.0" if code == "en" and page is None else "0.8"
            entries.append(
                "  <url>\n    <loc>%s</loc>\n    <lastmod>%s</lastmod>\n    <changefreq>monthly</changefreq>\n"
                "    <priority>%s</priority>%s\n  </url>" % (url(code, page), lastmod, priority, alternates)
            )
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" '
        'xmlns:xhtml="http://www.w3.org/1999/xhtml">\n' + "\n".join(entries) + "\n</urlset>\n"
    )


def main():
    check = "--check" in sys.argv[1:]
    template = (SITE / "template.html").read_text(encoding="utf-8")
    problems, stale = [], []

    outputs = [build(code, page, template, problems)
               for page in [None] + list(PAGES) for code in page_languages(page)]
    problems = sorted(set(problems))
    sitemap_path = DOCS / "sitemap.xml"
    # Keep the sitemap's date unless the pages actually changed.
    previous = sitemap_path.read_text(encoding="utf-8") if sitemap_path.exists() else ""
    found = re.search(r"<lastmod>(.*?)</lastmod>", previous)
    pages_changed = any(not path.exists() or path.read_text(encoding="utf-8") != page for path, page in outputs)
    lastmod = date.today().isoformat() if pages_changed or not found else found.group(1)
    outputs.append((sitemap_path, sitemap(lastmod)))

    for path, page in outputs:
        if path.exists() and path.read_text(encoding="utf-8") == page:
            continue
        stale.append(str(path.relative_to(ROOT)))
        if not check:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(page, encoding="utf-8")

    for problem in problems:
        print("warning: " + problem, file=sys.stderr)
    if check:
        if stale:
            print("out of date: " + ", ".join(stale), file=sys.stderr)
        return 1 if stale or problems else 0
    print("wrote " + ", ".join(stale) if stale else "nothing to write")
    return 0


if __name__ == "__main__":
    sys.exit(main())
