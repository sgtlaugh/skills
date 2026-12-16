#!/usr/bin/env bash
# cards.sh <add | due | answer | session | stats>: the questions you missed, asked again a week and then a month later.
# State lives in QUELANA_STATE (default ~/.local/state/quelana), never in the repo.
exec python3 -I - "$@" <<'PY'
"""
  cards.sh add --file <card.json>          a card you missed: {id, pr, context, question, options, answer, quote, why, permalink}
  cards.sh due [--date YYYY-MM-DD] [--max 3] the cards due for a re-ask, oldest first, as a JSON array
  cards.sh answer <id> right|wrong [--date] right moves it on (a week, then a month, then retired); wrong starts over
  cards.sh session <right> <asked> [--date] logs a session, for streaks and bests
  cards.sh stats [--date]                  sessions, weekly streak, best score (3+ questions), last session, cards, as JSON
"""
import argparse, datetime, json, os, sys

STATE = os.path.expanduser(os.environ.get('QUELANA_STATE', '~/.local/state/quelana'))
CARDS, SESSIONS = os.path.join(STATE, 'cards.json'), os.path.join(STATE, 'sessions.jsonl')
# Box 1 waits a week, box 2 a month; past box 2 a card is retired (Cepeda 2008: the gap grows with the retention wanted)
WAIT = {1: 7, 2: 30}


def load():
    if not os.path.exists(CARDS):
        return {}
    try:
        return json.load(open(CARDS))
    except json.JSONDecodeError:
        sys.exit(f'cards: {CARDS} is not JSON; fix or move it, and nothing else is lost')


def save(cards):
    os.makedirs(STATE, exist_ok=True)
    tmp = CARDS + '.tmp'
    with open(tmp, 'w') as fh:
        json.dump(cards, fh, indent=1)
    os.replace(tmp, CARDS)


def day(s):
    return datetime.date.fromisoformat(s) if s else datetime.date.today()


ap = argparse.ArgumentParser(prog='cards.sh')
sub = ap.add_subparsers(dest='cmd', required=True)
ad = sub.add_parser('add'); ad.add_argument('--file', required=True)
d = sub.add_parser('due'); d.add_argument('--date'); d.add_argument('--max', type=int, default=3)
an = sub.add_parser('answer'); an.add_argument('id'); an.add_argument('result', choices=['right', 'wrong']); an.add_argument('--date')
se = sub.add_parser('session'); se.add_argument('right', type=int); se.add_argument('asked', type=int); se.add_argument('--date')
st = sub.add_parser('stats'); st.add_argument('--date')
a = ap.parse_args()
# The session log needs no cards: a broken cards.json must not cost the session
cards = load() if a.cmd != 'session' else {}

if a.cmd == 'add':
    # A file, never stdin (this script arrives on stdin) nor an argument (an apostrophe in a question breaks the quoting)
    card = json.load(open(os.path.expanduser(a.file)))
    if not card.get('id') or not card.get('question'):
        sys.exit('cards: a card needs an id and a question')
    today = datetime.date.today()
    old = cards.get(card['id'])
    if old and not old.get('retired'):
        # Missing a waiting card twice in one session is still one miss
        print(f"cards: {card['id']} is already waiting, due {old['due']}")
    else:
        cards[card['id']] = dict(card, box=1, due=(today + datetime.timedelta(days=WAIT[1])).isoformat(), added=today.isoformat())
        save(cards)
elif a.cmd == 'due':
    today = day(a.date)
    due = sorted((c for c in cards.values() if c.get('box') in WAIT and day(c['due']) <= today), key=lambda c: c['due'])
    print(json.dumps(due[:a.max], indent=1))
elif a.cmd == 'answer':
    c = cards.get(a.id)
    if not c:
        sys.exit(f'cards: no card {a.id}')
    today = day(a.date)
    c['box'] = c['box'] + 1 if a.result == 'right' else 1
    if c['box'] in WAIT:
        c['due'] = (today + datetime.timedelta(days=WAIT[c['box']])).isoformat()
    else:
        c['retired'] = today.isoformat()
    save(cards)
elif a.cmd == 'session':
    os.makedirs(STATE, exist_ok=True)
    with open(SESSIONS, 'a') as fh:
        fh.write(json.dumps({'date': day(a.date).isoformat(), 'right': a.right, 'asked': a.asked}) + '\n')
else:
    today = day(a.date)
    sessions = [json.loads(l) for l in open(SESSIONS) if l.strip()] if os.path.exists(SESSIONS) else []
    sessions.sort(key=lambda s: s['date'])
    weeks = {day(s['date']).isocalendar()[:2] for s in sessions}
    streak, w = 0, today
    # A week with no session yet doesn't break the streak until it is over
    if w.isocalendar()[:2] not in weeks:
        w -= datetime.timedelta(days=7)
    while w.isocalendar()[:2] in weeks:
        streak += 1
        w -= datetime.timedelta(days=7)
    # A best needs 3 or more questions, so a one-question week can't hold it; the latest of a tie is the best
    scored = [s for s in sessions if s.get('asked', 0) >= 3]
    best = max(scored, key=lambda s: (s['right'] / s['asked'], s['asked'], s['date']), default=None)
    print(json.dumps({'sessions': len(sessions), 'weekly_streak': streak,
                      'best': f"{best['right']}/{best['asked']} on {best['date']}" if best else None,
                      'last': f"{sessions[-1]['right']}/{sessions[-1]['asked']} on {sessions[-1]['date']}" if sessions else None,
                      'last_date': sessions[-1]['date'] if sessions else None,
                      'last_is_best': bool(sessions and best and best is sessions[-1]),
                      'waiting': sum(1 for c in cards.values() if c.get('box') in WAIT),
                      'due_now': sum(1 for c in cards.values() if c.get('box') in WAIT and day(c['due']) <= today),
                      'retired': sum(1 for c in cards.values() if c.get('retired'))}, indent=1))
PY
