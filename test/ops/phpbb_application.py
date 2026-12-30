#!/usr/bin/env python3
"""Exercise the synthetic native phpBB application over a loopback-only HTTP session."""
from html.parser import HTMLParser
from http.cookiejar import CookieJar
from pathlib import Path
from urllib.parse import urlencode, urljoin, urlsplit
from urllib.error import HTTPError
from urllib.request import build_opener, HTTPCookieProcessor, HTTPRedirectHandler, ProxyHandler, Request
import html
import json
import os
import re
import sys
import time

if os.environ.get("DISPOSABLE_TEST") != "yes" or len(sys.argv) != 4:
    raise SystemExit("Use DISPOSABLE_TEST=yes phpbb_application.py held|released /private/scratch port")
phase, folder, port = sys.argv[1:]
assert phase in {"held", "released"} and port.isdecimal() and 1024 <= int(port) <= 65535
ROOT = Path(folder).resolve()
assert ROOT.is_dir() and (ROOT.stat().st_mode & 0o077) == 0
BASE = f"http://localhost:{port}/"
IDENTITY = urlsplit(BASE).netloc
IDS = json.loads((ROOT / "ids.json").read_text())
HISTORY_TERMS = {
    "zebraverdict": "archived moderation reason", "cobaltwarning": "archived warning",
    "quartzreport": "archived report", "violetnote": "archived staff note",
    "saffronrevision": "protected prior text", "onyxremoved": "protected removed body",
    "emberpending": "protected pending body",
}
OUT = ROOT / ("web-" + phase)
OUT.mkdir(mode=0o700, exist_ok=True)


def require(condition, message):
    if not condition:
        raise AssertionError(message)


class Forms(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.forms = []
        self.active = None

    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if tag == "form":
            self.active = {"id": values.get("id"), "class": values.get("class", ""), "action": values.get("action", ""), "fields": {}, "buttons": {}}
            self.forms.append(self.active)
        elif tag == "input" and self.active is not None and values.get("name"):
            if values.get("type", "text") == "hidden":
                self.active["fields"][values["name"]] = values.get("value", "")
            elif values.get("type") == "submit":
                self.active["buttons"][values["name"]] = values.get("value", "")

    def handle_endtag(self, tag):
        if tag == "form":
            self.active = None


def local(url):
    target = urlsplit(url)
    return target.scheme == "http" and target.netloc == IDENTITY


class LocalRedirect(HTTPRedirectHandler):
    def redirect_request(self, request, file, code, message, headers, url):
        require(local(url), "Unexpected off-lab redirect")
        return super().redirect_request(request, file, code, message, headers, url)


def browser():
    opener = build_opener(ProxyHandler({}), HTTPCookieProcessor(CookieJar()), LocalRedirect())
    opener.addheaders = [("User-Agent", "RubyBoard synthetic local phpBB application fixture")]
    return opener


def text(markup):
    return " ".join(html.unescape(re.sub(r"<[^>]*>", " ", markup)).split())


def visit(opener, path, save, data=None):
    url = urljoin(BASE, path)
    require(local(url), "Unexpected off-host request")
    payload = urlencode(data).encode() if data is not None else None
    try:
        response = opener.open(Request(url, data=payload), timeout=20)
    except HTTPError as error:
        if error.code not in {403, 404}:
            raise
        # Native forbidden/not-found pages are part of the ACL test.
        response = error
    page = response.read().decode("utf-8", errors="strict")
    (OUT / f"{save}.html").write_text(page)
    require("SQL ERROR [" not in page and "<title>General Error" not in page and "Fatal error:" not in page, f"Native PHP error in {save}")
    # Native historical text should never become web content, including for
    # administrators on their ordinary moderation pages.
    for term, phrase in HISTORY_TERMS.items():
        require(f"{term} {phrase}" not in text(page), f"Protected archive appeared in {save}")
    return page


def login(name, password):
    opener = browser()
    page = visit(opener, "ucp.php?mode=login", f"{name}-login")
    parser = Forms()
    parser.feed(page)
    form = next(item for item in parser.forms if item["id"] == "login")
    fields = form["fields"] | {"username": name, "password": password, "login": "Login"}
    time.sleep(1.1)
    result = visit(opener, form["action"], f"{name}-authenticated", fields)
    require("You have been successfully logged in" in text(result) or "Logout" in text(result), f"{name} sign-in failed")
    return opener


def topic_url(topic, start=0):
    forum = IDS["forum"]["2" if topic == 3 else "1"]
    return f"viewtopic.php?f={forum}&t={IDS['topic'][str(topic)]}&start={start}"


def forum_url(forum):
    return f"viewforum.php?f={IDS['forum'][str(forum)]}"


def search(opener, term, name):
    return visit(opener, "search.php?" + urlencode({"keywords": term, "sr": "posts"}), f"{name}-search-{term}")

def search_text(page):
    # Exclude the per-account header notification menu, which can include a
    # legitimate new pending-post title irrespective of the searched term.
    parts = page.split('<h2 class="searchresults-title">', 1)
    return text(parts[1]) if len(parts) == 2 else ""


def see_title(page, title, allowed, context):
    require((title in text(page)) == allowed, f"Wrong title visibility: {context} {title}")


def see_body(page, phrase, allowed, context):
    require((phrase in text(page)) == allowed, f"Wrong body visibility: {context} {phrase}")


password = (ROOT / "test-password").read_text()
admin_password = (ROOT / "admin-password").read_text()
accounts = {
    "guest": browser(), "LabReader": login("LabReader", password),
    "LabModerator": login("LabModerator", password), "LabAdmin": login("LabAdmin", admin_password),
}
public_title, private_title = "Lab public traversal", "Lab confidential discussion"
public_body = "Amberlattice public café & <sample>"
private_body = "Indigolocker confidential café & field notes"
for name, opener in accounts.items():
    public = phase == "released"
    private = phase == "released" and name in {"LabModerator", "LabAdmin"}
    index = visit(opener, "index.php", f"{name}-index")
    see_title(index, "Lab public forum", public, name)
    see_title(index, "Lab staff space", private, name)
    public_forum = visit(opener, forum_url(1), f"{name}-public-forum")
    private_forum = visit(opener, forum_url(2), f"{name}-private-forum")
    see_title(public_forum, public_title, public, name)
    see_title(private_forum, private_title, private, name)
    public_topic = visit(opener, topic_url(1), f"{name}-public-topic")
    private_topic = visit(opener, topic_url(3), f"{name}-private-topic")
    see_body(public_topic, public_body, public, name)
    see_body(public_topic, "Second public fixture reply", public, name)
    see_body(private_topic, private_body, private, name)
    see_body(private_topic, "Staff-only followup secretpassage", private, name)
    see_body(public_topic, "Third fixture reply paginatecheck", False, name)
    page_two = visit(opener, topic_url(1, start=2), f"{name}-public-page-two")
    if public and "Fixture native reply nativereplycheck" in text(page_two) and "Third fixture reply paginatecheck" not in text(page_two):
        # A resumed run can encounter phpBB's pending-reply page boundary.
        # The approved third post is checked again after native approval.
        print(f"{name}: pending native reply temporarily occupies the second page")
    else:
        see_body(page_two, "Third fixture reply paginatecheck", public, name)
    direct_post = visit(opener, f"viewtopic.php?p={IDS['post']['5']}#p{IDS['post']['5']}", f"{name}-private-post")
    see_body(direct_post, private_body, private, name)
    for term, title, allowed in (("amberlattice", public_title, public), ("indigolocker", private_title, private)):
        results = search(opener, term, name)
        require((title in search_text(results)) == allowed, f"Wrong search result: {name} {title}")
    for term in HISTORY_TERMS:
        results = search(opener, term, name)
        require(public_title not in search_text(results) and private_title not in search_text(results), f"Historical term found a current topic: {name} {term}")
    if name in {"LabModerator", "LabAdmin"}:
        form = visit(opener, f"mcp.php?i=reports&mode=reports&f={IDS['forum']['2']}", f"{name}-report-queue")
        for term in HISTORY_TERMS:
            require(term not in text(form), f"Protected history entered native {name} report queue")
    print(f"{phase}: {name} index, forum, paged thread, direct post, current and historical search checks passed")

if phase == "released":
    reader = accounts["LabReader"]
    locked = visit(reader, topic_url(2), "LabReader-locked-topic")
    require("Goldenlock fixture locked post" in text(locked) and "locked" in text(locked).lower(), "Locked topic not displayed")
    locked_reply = visit(reader, f"posting.php?mode=reply&f={IDS['forum']['1']}&t={IDS['topic']['2']}", "LabReader-locked-reply")
    parser = Forms()
    parser.feed(locked_reply)
    require(not any(form["id"] == "postform" for form in parser.forms), "Nonstaff member obtained reply form for locked topic")
    existing = visit(reader, topic_url(1, 2), "LabReader-before-reply")
    if "Fixture native reply nativereplycheck" not in text(existing):
        open_reply = visit(reader, f"posting.php?mode=reply&f={IDS['forum']['1']}&t={IDS['topic']['1']}", "LabReader-reply-form")
        parser = Forms()
        parser.feed(open_reply)
        form = next(item for item in parser.forms if item["id"] == "postform")
        require("form_token" in form["fields"], "Native reply form token missing")
        time.sleep(1.1)
        visit(reader, form["action"], "LabReader-reply-result", form["fields"] | {
            "subject": "Re: Lab public traversal", "message": "Fixture native reply nativereplycheck", "post": "Submit",
        })
    refreshed = visit(reader, topic_url(1, 2), "LabReader-replied-topic")
    require("Fixture native reply nativereplycheck" in text(refreshed), "Native reply not found on second page")
    pending_guest = visit(accounts["guest"], topic_url(1, 2), "guest-before-approval")
    if "Fixture native reply nativereplycheck" not in text(pending_guest):
        require("not visible to other users until it has been approved" in text(refreshed), "Member reply is neither approved nor awaiting moderation")
        hidden_results = search(accounts["guest"], "nativereplycheck", "guest-before-approval")
        require(public_title not in search_text(hidden_results), "Unapproved reply leaked through guest search")
        moderator = accounts["LabModerator"]
        pending = visit(moderator, topic_url(1, 2), "LabModerator-pending-reply")
        require("Fixture native reply nativereplycheck" in text(pending), "Moderator cannot read pending reply")
        parser = Forms()
        parser.feed(pending)
        forms = [item for item in parser.forms if "mcp_approve" in item["class"].split() and "action[approve]" in item["buttons"]]
        require(len(forms) == 1, "Expected one native approval form")
        form = forms[0]
        time.sleep(1.1)
        confirmation = visit(moderator, form["action"], "LabModerator-approve-confirm", form["fields"] | {
            "action[approve]": form["buttons"]["action[approve]"],
        })
        parser = Forms()
        parser.feed(confirmation)
        confirm = next(item for item in parser.forms if item["id"] == "confirm")
        time.sleep(1.1)
        visit(moderator, confirm["action"], "LabModerator-approve-result", confirm["fields"] | {
            "confirm": confirm["buttons"]["confirm"],
        })
    refreshed_guest = visit(accounts["guest"], topic_url(1, 2), "guest-replied-topic")
    require("Fixture native reply nativereplycheck" in text(refreshed_guest), "Native reply not visible to guest")
    require("Third fixture reply paginatecheck" in text(refreshed_guest), "Approved original reply omitted after moderation")
    results = search(reader, "nativereplycheck", "LabReader")
    require(public_title in search_text(results), "Incremental native search failed after reply")
    print("released: native locked-topic reply denied, public member reply posted, held from guest, approved through native moderator form and found through search")
