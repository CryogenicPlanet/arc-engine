#!/usr/bin/env python3
"""Checks that the engine can make every callback Arc's app handles.

Each entry of app_callbacks.inc needs a message in arc/ that running code can get to, or a reason in SILENT.
A declaration, a respondsToSelector: check or a function nobody calls doesn't count. Each hook that arc/ sets has to run
in a Chromium patch, and each observation has to start. It goes by names in the source, so it doesn't see that code comes
after a return or in a branch that never runs, or that a call comes at the wrong moment; the recordings and the live
checks do that. It only reads files. package-engine.sh and package-release.sh run it:

  python3 tests/recorder/callbacks.py
"""
import glob
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

# Why our engine doesn't make a callback. "Gap" is something Arc's engine does and ours should do too. "Recordings" are
# those of Arc's engine in results/golden. Remove an entry when the engine starts to make the call.
SILENT = {
    "Gap: Arc never offers to translate a page. Arc's engine tells it the page's language and how a translation is "
    "going (0x446dc28); our ArcBrowserWindow::ShowTranslateBubble does nothing": [
        "webContents:didDetermineSourceLanguage:isTranslateEnabled:targetLanguage:isTranslationPending:",
        "webContents:showTranslateBubble:withTargetLanguage:",
        "webContentsShowTranslateInProgress:",
        "webContents:showTranslateComplete:",
        "webContents:showTranslateError:",
        "webContents:onTranslateCompleteToLanguage:",
        "webContents:onTranslateError:",
    ],
    "Gap: a link to another app shows Chrome's dialog instead of Arc's (0x44dd6c8)": [
        "webContents:showExternalProtocolDialog:",
    ],
    "Gap: an extension's side panel doesn't open. Only ArcBrowserSidePanel's showContents: sends these, and nothing "
    "calls it": [
        "sidePanel:didShow:",
        "sidePanel:didUpdateTitle:",
        "sidePanelWillUnhide:",
    ],
    "Gap: Arc isn't told a page's volume, and setVolume:error: always fails": [
        "webContents:didChangeVolume:",
    ],
    "Gap: Arc's engine lets Arc show these dialogs; ours leaves them to Chrome. Not in the recordings": [
        "webContents:askForExtensionInstallationConsent:completion:",
        "webContents:askForExtensionUninstallationConsent:completion:",
        "browserContext:extensionPermissionPrompt:extensionInfo:withMessages:completion:",
        "webContents:showWebUIDialog:",
        "webContents:didCloseWebUIDialog:",
    ],
    "Gap: we don't have the page Arc edits a Boost's code in, which starts these": [
        "boostIDEDidOpen:",
        "boostIDEWillClose:",
        "boostIDE:didRequestExecuteCommand:jsonString:",
    ],
    "Gap: Arc's engine can report these, but no recording has them, and nobody has looked at what Arc does then": [
        "didChangeBrowserContextAttributes:",
        "didRequestDevToolsDebugging:",
        "browserContext:devToolsNeedsConfirmation:withMessage:completion:",
        "browserContext:showDevTools:for:",
        "browserContext:didCloseDevTools:",
        "webContentsDevTools:needsConfirmation:completion:",
        "didStartRestoringSession:",
        "didSkipRestoringSession:",
        "didFinishRestoringSession:",
        "browser:getTabGroupWithId:completion:",
        "webContents:didCaptureImage:",
        "webContents:didShowWebUI:",
        "webContents:didDestroyWebUI:newURL:",
        "webContents:onHighCPUUsageWhileInBackground:intervalDurationSeconds:",
        "webContentsSelect:shouldActivate:",
        "webContentsDidClickPipBackToTabButton:",
        "webContentsDidClickPipCloseButton:",
        "webContentsDidClickPipSettingsButton:",
    ],
    "No recording has it, though Arc asks for it in all of them": [
        "webContents:didSampleTopBandColor:shouldCrossfade:",
    ],
    "Arc's engine doesn't send these: it puts DevTools' toolbox under the page itself, as ours does (seen live)": [
        "webContents:showDevToolsToolbox:",
        "webContents:updateDevToolsToolbox:",
    ],
    "Arc's app does nothing when it gets these": [
        "didImportSessionWindows:",
        "browserContextPreferences:didAddSearchEngine:by:",
    ],
    "Arc's engine doesn't have this name either": [
        "didImportLockDialogShow:withDialogBody:completion:",
    ],
    "No caller found in Arc's engine, and not in the recordings": [
        "didCreateNewBrowser:",
        "webContentsWantsOverscrollSwipeEvents:",
    ],
    "By their names, for the chat pages of Dia, The Browser Company's other browser. Not in the recordings": [
        "browser:didAskAbout:",
        "browser:didAskAboutImage:",
        "browserContext:allowedArtifactImageSourcesForSessionID:folderName:",
        "browserContext:shouldAllowArtifactNavigationToURL:forSessionID:folderName:",
        "webContents:promptForArtifactLinkPermissionToURL:willNavigate:forSessionID:folderName:completion:",
        "browserContext:chatDataStreamOpenRequestedForChatId:update:completion:",
        "browserContext:chatDataStreamCloseRequestedForChatId:completion:",
        "browserContext:sendChatDataToChatId:data:completion:",
        "browserContext:diaResourceRequestedForType:resourceID:completion:",
        "browserContext:featureFlagsSubscribe:",
        "browserContext:productConnectionOpenRequestedForID:target:update:completion:",
        "browserContext:productConnectionCloseRequestedForID:completion:",
        "browserContext:productConnectionReceivedMessageForID:payload:completion:",
        "webContents:onFrameToChatAssociationRequestForChatId:frameId:updateCallback:completion:",
        "webContents:onFrameToChatDisassociationRequestForChatId:frameId:completion:",
        "webContents:onSendChatDataToFrameForChatId:frameId:data:completion:",
    ],
}

IDENT = r"[A-Za-z_]\w*"


def strip(text):
    """Blanks comments and the contents of strings, keeping lengths and lines."""
    def blank(match):
        found = match.group(0)
        keep = 1 if found[0] in "\"'" else 0
        return found[:keep] + re.sub(r"[^\n]", " ", found[keep:len(found) - keep]) + found[len(found) - keep:]
    comment, string, char = r"//[^\n]*|/\*.*?\*/", r'"(?:\\.|[^"\\\n])*"', r"(?<![0-9A-Fa-f])'(?:\\.|[^'\\\n])*'"
    return re.sub("|".join((comment, string, char)), blank, text, flags=re.S)


def without_declarations(text):
    blank = lambda match: re.sub(r"[^\n]", " ", match.group(0))
    return re.sub(r"^(?:ARC_EXPORT\s+)?@(?:protocol\b(?![^\n]*;)|interface\b).*?^@end", blank, text, flags=re.S | re.M)


def functions(text):
    """Yields (name, header, body) of every function and method."""
    start, stack = 0, []
    tokens = r"[{};]|^@(?:implementation|end|synthesize|dynamic|property)\b[^\n]*|^#[^\n]*"
    for match in re.finditer(tokens, text, flags=re.M):
        token, top = match.group(0), all(is_scope for _, _, is_scope in stack)
        if token == "{":
            header = text[start:match.start()]
            is_scope = top and scope(header)
            stack.append((header, match.end(), is_scope))
            if is_scope:
                start = match.end()
        elif token == "}":
            if not stack:
                continue
            header, begin, is_scope = stack.pop()
            if all(outer for _, _, outer in stack):
                if not is_scope:
                    yield name(header), header, text[begin:match.start()]
                start = match.end()
        elif top:
            start = match.end()


def scope(header):
    """Whether the braces after |header| can hold functions, like those of a namespace or a class."""
    header = re.sub(r"^\s*#[^\n]*$", "", header, flags=re.M).strip()
    header = re.sub(r"^(?:(?:public|private|protected)\s*:\s*)+", "", header)
    return bool(re.match(r"(?:inline\s+)?namespace\b|extern\s*$|extern\s+\"|@implementation\b|"
                         r"(?:template\s*<.*?>\s*)?(?:class|struct|union|enum)\b(?!.*\)\s*(?:const)?\s*$)", header, re.S))


def name(header):
    """The name of the function or the selector of the method that |header| starts."""
    header = re.sub(r"^\s*#[^\n]*$", "", header, flags=re.M)
    method = re.search(r"(?:^|\n)\s*[-+]\s*\((.*)", header, re.S)
    if method:
        return selector(re.sub(r"\([^()]*(?:\([^()]*\)[^()]*)*\)", " ", "(" + method.group(1)))
    header = re.sub(r"__attribute__\s*\(\(.*?\)\)\)?", "", header)
    found = re.search(r"(~?" + IDENT + r"|operator\W+)\s*\(", header)
    return found.group(1) if found else ""


def selector(text):
    """The selector of a message or a declaration, given its text with everything in brackets removed."""
    parts = re.findall(r"(?<![\w?:])(" + IDENT + r"):(?!:)", text)
    if parts:
        return "".join(p + ":" for p in parts)
    last = re.findall(IDENT, text)
    return last[-1] if last else ""


def messages(text):
    """The selector of every [receiver message] in |text|."""
    opened, inner, out = [], [], []
    pairs = {")": "(", "]": "[", "}": "{"}
    for char in text:
        if char in "([{":
            opened.append(char)
            inner.append([])
        elif char in pairs:
            if not opened:
                continue
            content = "".join(inner.pop())
            if opened.pop() == "[" and char == "]":
                if re.search(r"\S\s+\S|\x01\s*\S", content):
                    out.append(selector(content))
            if inner:
                inner[-1].append("\x01")
        elif inner:
            inner[-1].append(char)
    return out


def sources():
    for path in sorted(glob.glob(os.path.join(ROOT, "arc/**/*"), recursive=True)):
        if path.endswith((".mm", ".cc", ".h")) and "/services/" not in path:
            yield path


def patched_files():
    """The lines our patches add to Chromium, without comments, for each file."""
    for patch in sorted(glob.glob(os.path.join(ROOT, "patches/*.patch"))):
        for part in re.split(r"^diff --git ", open(patch).read(), flags=re.M)[1:]:
            added = "".join(line[1:] for line in part.splitlines(True) if line.startswith("+") and not line.startswith("+++ "))
            yield strip(added)


def runs(hook, text):
    """Whether |text| runs |hook|: directly, or through the variable it was put in."""
    if re.search(rf"\b{hook}\(\)\s*\.\s*Run\s*\(", text):
        return True
    for match in re.finditer(rf"\b({IDENT})\s*=\s*(?:\w+::)*{hook}\(\)", text):
        # Up to where the same name is used for something else.
        rest = re.split(rf"\b{match.group(1)}\s*=[^=]", text[match.end():])[0]
        if re.search(rf"\b{match.group(1)}\s*\.\s*Run\s*\(", rest):
            return True
    return False


def unused_connections(everything, live, patched):
    """What arc/ sets up with Chromium but nothing uses: hooks that no patch runs, and observations that never start."""
    for path, text in everything:
        for hook in re.findall(r"\b(Get\w+Hook)\(\)\s*=(?!=)", text):
            if not any(runs(hook, added) for added in patched):
                yield f"{hook} is set in {path}, but no patch runs it"
        for member in re.findall(r"\bbase::Scoped(?:MultiSource)?Observation<[^;{}]*>\s*(\w+)\s*\{", text):
            if not any(re.search(rf"\b{member}\s*\.\s*(?:Observe|AddObservation)\s*\(", body) for body in live[os.path.splitext(path)[0]]):
                yield f"{member} in {path} never starts to observe"


def reached(found, text, patched):
    """The functions that something calls, starting from those the system, Chromium or Arc's app calls."""
    api = set()
    for line in open(os.path.join(ROOT, "arc/tools/arccore-1.170.0-objc.tsv")):
        row = line.rstrip("\n").split("\t")
        if row[0] == "M":
            api.add(row[3])
    chromium_calls = set(re.findall(IDENT, "\n".join(patched)))
    # Chromium calls its observers and delegates, also those defined away from their class.
    overrides = set(re.findall(r"(" + IDENT + r")\s*\([^;{}]*\)[^;{}()]*\boverride\b", text))
    by_name = {}
    for function in found:
        by_name.setdefault(function[0], []).append(function)
    queue = [f for f in found if f[0] in api | chromium_calls | overrides or f[0].startswith("~") or
             re.search(r"\bconstructor\b|\bARC_EXPORT\b|extern\s+\"", f[1])]
    seen = {id(f) for f in queue}
    while queue:
        _, header, body, _ = queue.pop()
        used = set(re.findall(IDENT, body + header.partition(")")[2]))
        used |= set(messages("{" + body + "}")) | set(re.findall(r"@selector\(([\w:]+)\)", body))
        for word in used:
            for other in by_name.get(word, []) + by_name.get("set" + word[:1].upper() + word[1:] + ":", []):
                if id(other) not in seen:
                    seen.add(id(other))
                    queue.append(other)
    return seen


def messages_sent(body):
    """The selectors a function sends: in brackets, as a property, or by hand."""
    sent = set(messages("{" + body + "}")) | set(re.findall(r"(?<=\w)\.([a-z]\w*)\b(?!\s*\()", body))
    if re.search(r"objc_msgSend|performSelector|NSInvocation", body):
        sent |= set(re.findall(r"@selector\(([\w:]+)\)", body))
    return sent


def main():
    everything = [(os.path.relpath(path, ROOT), without_declarations(strip(open(path).read()))) for path in sources()]
    found = [(n, h, b, path) for path, text in everything for n, h, b in functions(text) if n]
    patched = list(patched_files())
    live = reached(found, "\n".join(text for _, text in everything), patched)
    senders = {}
    for function in found:
        for sent in messages_sent(function[2]):
            senders.setdefault(sent, []).append(function)

    listed = open(os.path.join(ROOT, "tests/recorder/app_callbacks.inc")).read()
    callbacks = set(re.findall(r'^\{"[^"]+", "([^"]+)"\}', listed, re.M))
    silent = {callback: reason for reason, group in SILENT.items() for callback in group}
    problems, stale = [], []
    for callback in sorted(callbacks):
        sending = senders.get(callback, [])
        senders_live = [f for f in sending if id(f) in live]
        if senders_live and callback in silent:
            stale.append(f"{callback} is sent now ({senders_live[0][3]}, {senders_live[0][0]}): remove it from SILENT")
        elif sending and not senders_live and callback not in silent:
            problems.append(f"{callback} is only sent by {sending[0][0]} in {sending[0][3]}, which nothing calls")
        elif not sending and callback not in silent:
            problems.append(f"{callback} isn't sent")
    missing = len(problems)
    # A class in a header has its functions in the source file of the same name.
    running = {os.path.splitext(path)[0]: [] for path, _ in everything}
    for function in found:
        if id(function) in live:
            running[os.path.splitext(function[3])[0]].append(function[2])
    problems += sorted(set(unused_connections(everything, running, patched)))
    problems += stale + [f"{callback} isn't a callback: remove it from SILENT" for callback in sorted(set(silent) - callbacks)]
    for problem in problems:
        print(problem)
    gaps = sum(reason.startswith("Gap:") for reason in silent.values())
    print(f"{len(callbacks)} callbacks: {len(callbacks) - len(silent) - missing} sent, {gaps} gaps, "
          f"{len(silent) - gaps} we don't need, {len(problems)} problems")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
