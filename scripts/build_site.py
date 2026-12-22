#!/usr/bin/env python3
"""Build the landing page in every language.

The page is written once, in site/template.html, with its text held in
site/i18n/<language>.json. English (en.json) is the source: change the wording there, add
the same keys to the other languages, and run this script. It writes docs/index.html for
English and docs/<language>/index.html for the rest, plus docs/sitemap.xml.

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


def url(code):
    folder = LANGUAGES[code][0]
    return BASE_URL + (folder + "/" if folder else "")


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


def switcher(current):
    links = []
    for code, (folder, _, name) in LANGUAGES.items():
        if code == current:
            links.append("<strong>%s</strong>" % name)
        else:
            links.append('<a href="/Preview3MF/%s" hreflang="%s" lang="%s">%s</a>'
                         % (folder + "/" if folder else "", code, code, name))
    return '<p class="langs">%s</p>' % " ".join(links)


def hreflang():
    lines = ['  <link rel="alternate" hreflang="%s" href="%s">' % (code, url(code)) for code in LANGUAGES]
    lines.append('  <link rel="alternate" hreflang="x-default" href="%s">' % url("en"))
    return "\n".join(lines)


def build(code, template, english, problems):
    strings = dict(english)
    if code != "en":
        translated = json.loads((SITE / "i18n" / (code + ".json")).read_text(encoding="utf-8"))
        missing = [key for key in english if not translated.get(key)]
        extra = [key for key in translated if key not in english]
        if missing:
            problems.append("%s: %d untranslated, shown in English: %s" % (code, len(missing), ", ".join(missing)))
        if extra:
            problems.append("%s: keys English no longer has: %s" % (code, ", ".join(extra)))
        strings.update({key: value for key, value in translated.items() if key in english and value})

    folder, locale, _ = LANGUAGES[code]
    page = template
    page = page.replace("{{FAQ_JSONLD}}", faq_structured_data(template, strings))
    page = page.replace("{{HREFLANG}}", hreflang())
    page = page.replace("{{SWITCHER}}", switcher(code))
    page = page.replace("{{LANG}}", code)
    page = page.replace("{{OG_LOCALE}}", locale)
    page = page.replace("{{CANONICAL}}", url(code))
    page = page.replace("{{ROOT}}", "../" if folder else "")
    page = re.sub(r"\{\{json:(\w+)\}\}", lambda m: json.dumps(strings[m.group(1)], ensure_ascii=False), page)
    page = re.sub(r"\{\{(\w+)\}\}", lambda m: strings[m.group(1)], page)
    return (DOCS / folder / "index.html"), page


def sitemap(lastmod):
    entries = []
    for code in LANGUAGES:
        alternates = "".join(
            '\n    <xhtml:link rel="alternate" hreflang="%s" href="%s"/>' % (other, url(other))
            for other in LANGUAGES
        )
        entries.append(
            "  <url>\n    <loc>%s</loc>\n    <lastmod>%s</lastmod>\n    <changefreq>monthly</changefreq>\n"
            "    <priority>%s</priority>%s\n  </url>" % (url(code), lastmod, "1.0" if code == "en" else "0.8", alternates)
        )
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" '
        'xmlns:xhtml="http://www.w3.org/1999/xhtml">\n' + "\n".join(entries) + "\n</urlset>\n"
    )


def main():
    check = "--check" in sys.argv[1:]
    template = (SITE / "template.html").read_text(encoding="utf-8")
    english = json.loads((SITE / "i18n" / "en.json").read_text(encoding="utf-8"))
    problems, stale = [], []

    outputs = [build(code, template, english, problems) for code in LANGUAGES]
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
