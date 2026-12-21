#!/usr/bin/env bash
# voice-gate.sh - mechanical gate for text about to be posted on GitHub (see references/github-voice.md)
#
# Usage: voice-gate.sh [--max-chars N] [--max-sentences N] [--evidence-max N] [file]   (stdin when no file)
#   --max-sentences: a prose paragraph may run at most N sentences, whatever its length
#   --evidence-max: a <details> block is evidence, held to N characters of its own and kept out of the two caps above
#   A JSON array of objects with a "body" (review comments) is checked per comment, plus the 5-comment cap.
#   Anything else is one comment.
# Exit 0 = clean (prints "voice-gate: clean"), 1 = violations (one per line on stdout), 2 = usage error.

max=600 maxs=0 evmax=0
while [ $# -gt 0 ]; do
    case "$1" in
        --max-chars) [ $# -ge 2 ] || { echo "voice-gate: --max-chars needs a number" >&2; exit 2; }; max="$2"; shift 2 ;;
        --max-chars=*) max="${1#*=}"; shift ;;
        --max-sentences) [ $# -ge 2 ] || { echo "voice-gate: --max-sentences needs a number" >&2; exit 2; }; maxs="$2"; shift 2 ;;
        --max-sentences=*) maxs="${1#*=}"; shift ;;
        --evidence-max) [ $# -ge 2 ] || { echo "voice-gate: --evidence-max needs a number" >&2; exit 2; }; evmax="$2"; shift 2 ;;
        --evidence-max=*) evmax="${1#*=}"; shift ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        *) break ;;
    esac
done
case "$max" in ''|*[!0-9]*) echo "voice-gate: --max-chars needs a number" >&2; exit 2 ;; esac
case "$maxs" in ''|*[!0-9]*) echo "voice-gate: --max-sentences needs a number" >&2; exit 2 ;; esac
case "$evmax" in ''|*[!0-9]*) echo "voice-gate: --evidence-max needs a number" >&2; exit 2 ;; esac

input=$(cat "${1:-/dev/stdin}") || exit 2
banned="$(dirname "$0")/references/banned-list.md"
[ -r "$banned" ] || { echo "voice-gate: can't read $banned" >&2; exit 2; }

json=false; count=1
if jq -e 'type == "array"' <<<"$input" >/dev/null 2>&1; then
    # Strings, or objects without a body, would gate nothing and pass as clean
    jq -e 'all(.[]; type == "object" and (.body | type) == "string")' <<<"$input" >/dev/null 2>&1 \
        || { echo "voice-gate: a JSON array must hold objects with a \"body\" string" >&2; exit 2; }
    json=true; count=$(jq length <<<"$input")
fi

# NUL-separated bodies; a shell variable can't hold NUL, so this streams straight into perl
emit() {
    if $json; then jq -j '.[] | .body + "\u0000"' <<<"$input"; else printf '%s\0' "$input"; fi
}

emit | MAX="$max" MAXS="$maxs" EVMAX="$evmax" COUNT="$count" BANNED="$banned" perl -CSD -0 -ne '
    BEGIN {
        our @phrases;
        open my $fh, "<:encoding(UTF-8)", $ENV{BANNED} or die "voice-gate: $ENV{BANNED}: $!\n";
        my $section = "";
        local $/ = "\n";
        while (<$fh>) {
            $section = $1 if /^## (.+)/;
            next unless $section =~ /^(Phrases to delete|Self-narration)/ && /^"/;
            # Each quoted phrase on the line is one entry ("A..." / "B..." lists alternatives). Inside a phrase,
            # [a/b/c] stands for any words, and a/b outside brackets is either word: "note/consider" is "note"
            # or "consider", never a phrase "consider" of its own
            for my $p (/"([^"]*)"/g) {
                $p =~ s/\.\.\.$//; $p =~ s/^\s+|\s+$//g;
                next unless length $p;
                (my $shape = $p) =~ s/\s*\[[^\]]*\]\s*/ \x00 /g;
                my @variants = ([]);
                for my $w (split /\s+/, $shape) {
                    my @alts = $w eq "\x00" ? ($w) : split m{/}, $w;
                    @variants = map { my $v = $_; map { [@$v, $_] } @alts } @variants;
                }
                for my $v (@variants) {
                    my $name = join " ", map { $_ eq "\x00" ? "[...]" : $_ } @$v;
                    my $re = join "\\S*(?:\\s+\\S+)*?\\s+", map { quotemeta } grep { length }
                        split /\s*\x00\s*/, join " ", @$v;
                    # A phrase that is a sentence of its own ("Period.") only counts where a sentence starts;
                    # mid-sentence it is the plain word ("the retention period.")
                    push @phrases, [$name, $p =~ /\.$/ ? qr/(?:^|(?<=[.!?]\s)|(?<=\n))$re(?![\w])/i : qr/(?<![\w])$re(?![\w])/i];
                }
            }
        }
        our $n = 0; our $bad = 0;
        if ($ENV{COUNT} > 5) { print "all: $ENV{COUNT} inline comments (max 5) - keep the five that change the merge decision\n"; $bad = 1 }
    }
    chomp; $n++;
    my $body = $_;
    my $tag = $ENV{COUNT} > 1 ? "comment $n" : "comment";
    my @v;

    # Walk fences once: language, length, <details> wrapping, suggestion size
    my ($in, $lang, $lines, $details, $prose, $lead, $evidence) = (0, "", 0, 0, "", "", "");
    for my $line (split /\n/, $body, -1) {
        if (!$in && $line =~ /^\s*(`{3,}|~{3,})\s*(\S*)/) {
            ($in, $lang, $lines) = (1, $2, 0);
            push @v, "code fence without a language (use ```text for plain output)" unless length $lang;
            next;
        }
        if ($in) {
            if ($line =~ /^\s*(`{3,}|~{3,})\s*$/) {
                $in = 0;
                push @v, "$lines-line code block outside <details> (over 15 lines goes in <details><summary>)" if $lines > 15 && !$details;
                push @v, "$lines-line suggestion block (suggestions are for fixes of 3 lines or fewer)" if $lang eq "suggestion" && $lines > 3;
            } else { $lines++ }
            next;
        }
        $details++ if $line =~ /<details>/i;
        $details-- if $line =~ m{</details>}i && $details > 0;
        # A quoted line holds the words of whoever asked (a reply quotes the question, then answers): none of
        # the rules for the writer apply to it, and it counts toward no length
        next if $line =~ /^\s*>/;
        $prose .= "$line\n";
        # Evidence still meets every content rule below; only the length and sentence caps leave it out
        if ($ENV{EVMAX} && ($details > 0 || $line =~ m{</?details>}i)) { $evidence .= "$line\n" } else { $lead .= "$line\n" }
    }
    push @v, "unclosed code fence" if $in;

    push @v, "em dash (use a hyphen)" if join("\n", grep { !/^\s*>/ } split /\n/, $body) =~ /\x{2014}/;
    push @v, "permalink pinned to \"$_\", not a commit SHA" for grep { !/^[0-9a-f]{7,40}$/ } $body =~ m{github\.com/[^/\s]+/[^/\s]+/(?:blob|tree)/([^/\s#)]+)}g;

    (my $text = $prose) =~ s/`[^`\n]+`//g;
    $text =~ s{<summary>.*?</summary>}{}gis;
    $text =~ s{https?://\S+}{}g;
    $text =~ s{\]\([^)]*\)}{]}g;

    # A link counts as its visible text: a permalink URL is not prose the reader has to get through
    my $len = length($lead =~ s/\[([^\]\n]*)\]\([^)\s]*\)/$1/gr =~ s/\s+$//r);
    push @v, "$len characters of prose (max $ENV{MAX}) - cut to the fact and the question" if $len > $ENV{MAX};
    my $elen = length($evidence =~ s{<summary>.*?</summary>}{}gisr =~ s/<\/?details>//gir =~ s/\[([^\]\n]*)\]\([^)\s]*\)/$1/gr =~ s/^\s+|\s+$//gr);
    push @v, "$elen characters in the evidence block (max $ENV{EVMAX}) - keep the facts, cut the words" if $ENV{EVMAX} && $elen > $ENV{EVMAX};
    push @v, "heading \"$1\" (comments are paragraphs)" if $text =~ /^(#{1,6}\s.*)$/m;
    push @v, "emoji \"$1\"" if $text =~ /([\x{1F300}-\x{1FAFF}\x{2600}-\x{27BF}\x{2B50}\x{2B06}\x{2934}\x{2935}\x{3030}\x{FE0F}])/;
    push @v, "severity tag \"$1\" (only **Minor nit:** is used)" if $text =~ /(\[(?:critical|warning|blocker|major|minor|nit|info|suggestion)\]|\*\*(?:critical|warning|blocker|major|severity)[^*]*\*\*)/i;
    # A link belongs on the words it backs ("one broker for [every task](url)"), not in trailing parentheses after
    # them: "(see [x](url))" makes the reader jump to learn what the sentence already should have said
    push @v, "link in parentheses \"$1\" - put the link on the words it backs, like [every task](url) or [`refresh_nest`](url)"
        if $prose =~ /(?<!`)(\(\s*\[[^\]\n]{1,60}\]\([^)\s]+\)[^()\n]{0,40}\))/;
    # "~31 minutes" reads like a model estimating; a person rounds it (30 minutes) or says about
    push @v, "approximate number \"$1\" - round it, or say about" if $text =~ /(?<![\w~])(~\s?\d[\d.,]*(?:\s?[a-zA-Z%]+)?)/;
    push @v, "praise filler \"$1\"" if $text =~ /\b(great (?:job|work|catch|question|pr|change)|(?:nice|good) (?:job|work|catch)|well done|kudos|awesome work|excellent work)\b/i;
    # Drafts reach for a colon four times as often as you do, mostly to open a list; a full sentence opens it instead
    (my $colons = $text) =~ s/\*\*[^*\n]+:\*\*|\d:\d|\.[A-Za-z]\w*:L?\d|:[a-z0-9_+-]+://g;
    push @v, "colon after \"$1\" - end the sentence there, or open the list with a full sentence" if $colons =~ /([^\s:][^\n:]{0,29}):/;
    # A drafting session can leave a note about its own process in the text (seen live: a line saying the gate
    # ran on "this draft"); posted under your name, it gives the whole comment away
    push @v, "note about drafting \"$1\" (delete the line: it talks about the draft, not the code)" if $text =~ /\b(voice[- ]gate(?:\.sh)?|before posting|as an AI\b|language model|(?:this|the) draft (?:comment|reply|note|review)|run it once more)/i;
    # Instruction-tuned models tack a present participle onto a clause 2-5x as often as people do (PNAS 2025);
    # only the empty ones are flagged, since ", making it" or ", using" often carry a real fact
    push @v, "trailing \"$1\" clause (say what it does in its own sentence)" if $text =~ /,\s+((?:thereby\s+)?(?:ensuring|highlighting|underscoring|reflecting|showcasing|emphasizing|fostering|solidifying)\b)/i;
    push @v, "contrast framing \"$1\"" if $text =~ /\b(it.?s not\b[^.\n]{1,80}?[,;.]\s*it.?s\b|not (?:just|only)\b[^.\n]{1,80}?\bbut\b)/i;
    # "X is A, not B." closes on a foil; without the "is" it is a comparison ("exact with long double, not double")
    push @v, "contrast framing \"$1\" (say what it is and stop)"
        if $text =~ /\b((?:is|are|was|were)\b[^,.!?\n]{1,40},\s+not\s+\w+(?:\s+\w+){0,2})[.!?](?=\s|$)/i
        || $text =~ /\b(\w+.?s\b[^,.!?\n]{1,40},\s+not\s+\w+(?:\s+\w+){0,2})[.!?](?=\s|$)/i && $1 =~ /^(?:that|it|this|there|what|here)\x27s/i;
    # Product names spelled in camel case (iOS, macOS, eBay) are words, not identifiers
    for my $id ($text =~ /(?<![\w.\/-])([a-z][a-z0-9]*_[a-z0-9_]+|[a-z]+[A-Z][A-Za-z0-9]*|\w+\(\)|[\w\/-]+\.(?:py|ts|tsx|js|go|rb|sh|md|json|ya?ml|toml|sql))(?![\w\/-])/g) {
        next if $id =~ /^(?:iOS|macOS|iPadOS|watchOS|tvOS|visionOS|iPhone|iPad|iPod|iCloud|iTunes|iMessage|eBay|eCommerce|jQuery|gRPC|pH)$/;
        push @v, "identifier \"$id\" outside backticks";
    }
    # Literals go in backticks: quoted UI text, error names, HTTP routes and sizes became code spans in your edits.
    # Bare status codes stay: you left 18 in your own comments.
    for my $q ($text =~ /(?<![\w"])["\x{201C}]([^"\x{201C}\x{201D}\n]{1,40})["\x{201D}](?![\w"])/g) {
        next if (() = $q =~ /\S+/g) > 5;
        push @v, "quoted literal \"$q\" - put UI text, values and messages in backticks";
    }
    push @v, "error name \"$1\" outside backticks" while $text =~ /(?<![\w.`])([A-Z][a-z]+[A-Za-z]*(?:Error|Exception))\b/g;
    push @v, "HTTP route \"$1\" outside backticks" if $text =~ /\b((?:GET|POST|PUT|PATCH|DELETE|HEAD)\s+\/[^\s;,)]*[^\s;,.)])/;
    push @v, "size \"$1\" outside backticks" if $text =~ /(?<![\w.])(\d+(?:\.\d+)?\s?(?:Ki|Mi|Gi|Ti)B?)\b/;
    # Arithmetic on a one-letter variable (N-1) and a comparison (N \x{2265} 2, count >= 3) are code
    push @v, "expression \"$1\" outside backticks" while $text =~ /(?<![\w`])([A-Za-z]\s?[-+*\/]\s?\d+|\w+\s?(?:\x{2265}|\x{2264}|\x{2260}|>=|<=|==|!=)\s?\w+)(?![\w`])/g;
    # A ticket key is clickable only as a link; UTF-8 and SHA-256 are not tickets
    (my $keys = $text) =~ s/\[[^\]\n]*\]//g;
    while ($keys =~ /(?<![\w\/-])([A-Z][A-Z0-9]+-\d+)\b/g) {
        my $k = $1;
        next if $k =~ /^(?:UTF|SHA|ISO|RFC|MD|AES|RSA|HMAC|TLS|SSL|IPV|ES|P|CP|UCS|KOI|WIN|X|H|F|T|MP|CVE)-/;
        push @v, "ticket \"$k\" is not a link - link it to its Jira page";
    }
    # References must be clickable: a file:line as a link to the blob, a PR in another repo as owner/repo#N
    # (GitHub autolinks only that form). Code spans count here: `a.py:12` in backticks is still not a link.
    (my $unlinked = $prose) =~ s/\[[^\]\n]*\]\([^)\s]*\)//g;
    (my $lead_unlinked = $lead) =~ s/\[[^\]\n]*\]\([^)\s]*\)//g;
    $lead_unlinked =~ s{https?://\S+}{}g;
    $unlinked =~ s{https?://\S+}{}g;
    # A file extension starts with a letter (so 16.9:1 and 10.30:15 are not files), and a host:port is not a file
    while ($unlinked =~ /(?<![\w\/.-])([\w\/.-]+\.[A-Za-z][A-Za-z0-9]{0,5}):(L?\d+(?:-L?\d+)?)\b/g) {
        my ($f, $l) = ($1, $2);
        next if $f !~ m{/} && $f =~ /\.(?:com|io|net|org|dev|app|cloud|internal|local|ai|co)$/i;
        push @v, "file reference \"$f:$l\" is not a link - link it to the blob at a commit SHA";
    }
    (my $refs = $unlinked) =~ s/`[^`\n]+`//g;
    push @v, "reference \"$1\" needs its owner (owner/$1) to link" while $refs =~ /(?<![\w\/.-])((?!(?:PR|pr|issue|Issue)#)[A-Za-z][\w.-]*#\d+)\b/g;
    for my $p (our @phrases) { push @v, "banned phrase \"$p->[0]\"" if $text =~ $p->[1] }

    # Short paragraphs: a wall of text gets skimmed. A prose paragraph (not a list item, quote or table) runs
    # at most ~320 characters, and more than 3 sentences only when they are short (240 characters in all); past that it splits, or its parallel facts become bullets.
    my $pn = 0;
    for my $para (split /\n\s*\n/, $lead_unlinked) {
        next if $para =~ /^\s*([-*>|]|\d+\.)\s/;
        (my $flat = $para) =~ s/\s+/ /g; $flat =~ s/^ | $//g;
        next unless length $flat;
        $pn++;
        my $sentences = () = $flat =~ /[^.!?]+(?:[.!?]+(?=\s|$)|$)/g;
        $sentences-- while $flat =~ /\b(?:e\.g|i\.e|etc|vs)\.\s/gi && $sentences > 1;
        push @v, "paragraph $pn runs $sentences sentences / " . length($flat) . " characters - split it, or turn its parallel facts into bullets"
            if length($flat) > 320 || ($sentences > 3 && length($flat) > 240) || ($ENV{MAXS} > 0 && $sentences > $ENV{MAXS});
    }

    # Once the comment has asked, a closing line that sums up or softens the ask says it twice
    my @paras = grep { /\S/ && !/^\s*([-*>|]|\d+\.)\s/ } split /\n\s*\n/, $prose =~ s/\[([^\]\n]*)\]\([^)\s]*\)/$1/gr;
    if (@paras > 1 && join("\n", @paras[0 .. $#paras - 1]) =~ /\?/
        && $paras[-1] =~ /\b(hard stance|main ask|to sum up|in short|in summary|leave it as is|that\x27s all from me)\b/i) {
        push @v, "closing line restates the ask (\"$1\") - stop at the last fact";
    }

    # Variety across one review: openings repeated comment to comment read as a template, and an
    # interjection is human once and a tic twice. "Well," as an opener reads as talking down.
    our (%opening, $interjections);
    (my $lead = $text) =~ s/^[\s*_>]+//;
    my $open = lc join " ", (split /\s+/, $lead =~ s/[^\w\s@\x27-]//gr)[0, 1];
    if (length $open > 2 && $ENV{COUNT} > 1) {
        push @v, "opens like comment $opening{$open} (\"$open ...\") - vary the openings" if $opening{$open};
        $opening{$open} //= $n;
    }
    push @v, "\"Well,\" as an opener reads as talking down" if $lead =~ /^well,/i;
    my @ij = $text =~ /(?:^|[.!?]\s+|\n)(hmm+|ahh?|oh|ooh|huh)\b[,.!]/gi;
    $interjections += @ij;
    push @v, "interjection \"$ij[-1]\" makes $interjections in one review (one at most)" if @ij && $interjections > 1;

    my %seen;
    for (grep { !$seen{$_}++ } @v) { print "$tag: $_\n"; $bad = 1 }
    END { print "voice-gate: clean\n" unless $bad; exit($bad ? 1 : 0) }
'
