export const BRIEF_TOPICS = ['iran', 'middle-east', 'us-politics', 'ukraine', 'jordan', 'world', 'explore'];

export function arrangeNewsForDisplay(entries) {
  const featured = entries.filter(entry => entry.imageLoaded).slice(0, 3);
  const featuredSet = new Set(featured);
  const remaining = entries.filter(entry => !featuredSet.has(entry));
  return {
    featured,
    remaining: [...remaining.filter(entry => entry.imageLoaded), ...remaining.filter(entry => !entry.imageLoaded)]
  };
}

const iran = /\b(iran\w*|tehran)\b/i;
const middleEast = /\b(iran\w*|tehran|israel\w*|palestin\w*|gaza|leban\w*|syria\w*|yemen\w*|houthi\w*|saudi\w*|jordan\w*|amman|middle east)\b/i;
const usPolitics = /\b(trump|biden|white house|congress|senate|senator\w*|republican\w*|democrat\w*|united states|us president|american president)\b/i;
const ukraine = /\b(ukrain\w*|russia\w*|kremlin|putin|kyiv|moscow)\b/i;
const jordan = /\b(jordan\w*|amman)\b/i;
const business = /\b(econom\w*|business\w*|market\w*|compan\w*|finance|financial|trade|technolog\w*)\b/i;

export const NEWS_FEEDS = [
  { id: 'france-world', label: 'France 24 world', topics: { world: null } },
  { id: 'france-middle-east', label: 'France 24 Middle East', topics: { 'middle-east': null, iran, jordan } },
  { id: 'france-americas', label: 'France 24 Americas', topics: { 'us-politics': usPolitics } },
  { id: 'france-europe', label: 'France 24 Europe', topics: { ukraine } },
  { id: 'france-business', label: 'France 24 business', topics: { explore: null } },
  { id: 'aljazeera', label: 'Al Jazeera', topics: { world: null, iran, 'middle-east': middleEast, 'us-politics': usPolitics, ukraine, jordan } },
  { id: 'wsj-world', label: 'The Wall Street Journal world', topics: { world: null, iran, 'middle-east': middleEast, ukraine, jordan } },
  { id: 'wsj-politics', label: 'The Wall Street Journal politics', topics: { 'us-politics': null } },
  { id: 'wsj-technology', label: 'The Wall Street Journal technology', topics: { explore: null } },
  { id: 'npr-world', label: 'NPR world', topics: { world: null, iran, 'middle-east': middleEast, ukraine, jordan } },
  { id: 'npr-politics', label: 'NPR politics', topics: { 'us-politics': null } },
  { id: 'rt', label: 'RT', topics: { world: null, iran, 'middle-east': middleEast, ukraine } },
  { id: 'jordan-news', label: 'Jordan News', topics: { jordan: null } },
  { id: 'roya-jordan', label: 'Roya News', topics: { jordan: null } },
  { id: 'jordan-times', label: 'Jordan Times via Google News', topics: { jordan: null } },
  { id: 'al-ghad', label: 'Al Ghad', topics: { jordan: null } },
  { id: '7iber', label: '7iber', topics: { jordan: null } },
  { id: 'petra', label: 'Petra via Google News', topics: { jordan: null } },
  { id: 'bbc-world', label: 'BBC News world', topics: { world: null, iran, 'middle-east': middleEast, 'us-politics': usPolitics, ukraine, jordan } },
  { id: 'bbc-middle-east', label: 'BBC News Middle East', topics: { 'middle-east': null, iran, jordan } },
  { id: 'bbc-business', label: 'BBC News business', topics: { explore: null } },
  { id: 'reuters', label: 'Reuters via Google News', topics: { world: null, iran, 'middle-east': middleEast, 'us-politics': usPolitics, ukraine, jordan, explore: business } },
  { id: 'ft-world', label: 'Financial Times world', topics: { world: null, iran, 'middle-east': middleEast, 'us-politics': usPolitics, ukraine, jordan } },
  { id: 'ft-business', label: 'Financial Times business', topics: { explore: null } }
];

export function articlesForTopic(feed, articles, topic) {
  if (!Object.hasOwn(feed.topics, topic) || !Array.isArray(articles)) return [];
  const pattern = feed.topics[topic];
  return pattern ? articles.filter(article => pattern.test(`${article.title || ''} ${article.summary || ''}`)) : articles;
}

const headlineStopWords = new Set([
  'a', 'an', 'and', 'as', 'at', 'by', 'for', 'from', 'in', 'of', 'on', 'or', 'the', 'to', 'with',
  'في', 'من', 'على', 'عن', 'إلى', 'الى', 'مع', 'هذا', 'هذه'
]);
const negativeWords = new Set(['no', 'not', 'never', 'deny', 'denies', 'denied', 'reject', 'rejects', 'rejected', 'لا', 'لم', 'ليس']);
const genericHeadlineWords = new Set(['no', 'new', 'after', 'breaking', 'live', 'why', 'how', 'what', 'who', 'when', 'where', 'says', 'first', 'has', 'latest', 'more', 'further']);

function headlineFingerprint(title = '') {
  const rawWords = title.normalize('NFKC').replace(/\p{M}/gu, '').match(/[\p{L}\p{N}]+/gu) || [];
  const words = rawWords.map(word => word.toLowerCase());
  return {
    words: new Set(words.filter(word => word.length > 1 && !headlineStopWords.has(word))),
    names: new Set(rawWords.filter(word => /^\p{Lu}/u.test(word) && word.length > 1)
      .map(word => word.toLowerCase())
      .filter(word => !headlineStopWords.has(word) && !genericHeadlineWords.has(word))),
    numbers: new Set(words.filter(word => /^\p{N}+$/u.test(word))),
    negative: words.some(word => negativeWords.has(word))
  };
}

function similarHeadlines(left, right) {
  if (left.words.size < 4 || right.words.size < 4 || left.negative !== right.negative) return false;
  if (left.numbers.size && right.numbers.size &&
      (left.numbers.size !== right.numbers.size || [...left.numbers].some(number => !right.numbers.has(number)))) return false;
  if ([...left.names].some(name => !right.words.has(name)) &&
      [...right.names].some(name => !left.words.has(name))) return false;
  const shared = [...left.words].filter(word => right.words.has(word)).length;
  const similarity = shared / (left.words.size + right.words.size - shared);
  return (shared >= 4 && similarity >= 0.7) ||
    (shared >= 6 && similarity >= 0.5 && shared / Math.min(left.words.size, right.words.size) >= 0.7);
}

export function mergeBriefing(groups, limit = 9, excluded = []) {
  const remaining = groups.map(group => [...group]);
  const items = [];
  const seen = new Set(excluded.flatMap(articleKeys));
  const fingerprints = excluded.map(article => headlineFingerprint(article.title));
  const cache = new WeakMap();
  function details(article) {
    if (!cache.has(article)) cache.set(article, { keys: articleKeys(article), headline: headlineFingerprint(article.title) });
    return cache.get(article);
  }
  function isDuplicate(article) {
    const { keys, headline } = details(article);
    return keys.some(key => seen.has(key)) || fingerprints.some(other => similarHeadlines(headline, other));
  }
  const counts = new Map();
  while (items.length < limit) {
    let added = false;
    for (const group of remaining) {
      let choice = -1;
      let lowest = Infinity;
      group.forEach((article, index) => {
        if (!article || !article.url || isDuplicate(article)) return;
        const count = counts.get(article.source) || 0;
        if (count < lowest) { choice = index; lowest = count; }
      });
      if (choice < 0) continue;
      const [article] = group.splice(choice, 1);
      const { keys, headline } = details(article);
      keys.forEach(key => seen.add(key));
      fingerprints.push(headline);
      counts.set(article.source, (counts.get(article.source) || 0) + 1);
      items.push(article);
      added = true;
      if (items.length >= limit) break;
    }
    if (!added) break;
  }
  return items;
}

function articleKeys(article) {
  const keys = [];
  if (article.url) {
    try {
      const url = new URL(article.url);
      url.hash = '';
      for (const key of [...url.searchParams.keys()]) {
        if (/^(utm_.+|fbclid|gclid|mod)$/i.test(key)) url.searchParams.delete(key);
      }
      url.searchParams.sort();
      keys.push(`url:${url.href}`);
    } catch {
      keys.push(`url:${article.url}`);
    }
  }
  if (article.title) keys.push(`title:${article.title.normalize('NFKC').trim().replace(/\s+/g, ' ').toLowerCase()}`);
  return keys;
}

function topicGroups(feeds, results, topics) {
  return topics.map(topic => feeds.flatMap((feed, index) => {
    const result = results[index];
    return result.status === 'fulfilled' ? articlesForTopic(feed, result.value.articles, topic) : [];
  }));
}

export function createBriefingSnapshotLoader(requestFeed, feeds = NEWS_FEEDS) {
  let current;
  let committed;
  const queue = [];
  let active = 0;
  function runQueued() {
    while (active < 4 && queue.length) {
      const { id, resolve, reject } = queue.shift();
      active++;
      Promise.resolve().then(() => requestFeed(id)).then(resolve, reject).finally(() => {
        active--;
        runQueued();
      });
    }
  }
  function scheduleFeed(id) {
    return new Promise((resolve, reject) => {
      queue.push({ id, resolve, reject });
      runQueued();
    });
  }
  function start() {
    const next = Promise.allSettled(feeds.map(feed => scheduleFeed(feed.id))).then(results => {
      if (!results.some(result => result.status === 'fulfilled')) throw results[0].reason;
      return { feeds, results, forYou: mergeBriefing(topicGroups(feeds, results, BRIEF_TOPICS), 9) };
    });
    current = next;
    next.then(
      () => { if (current === next) committed = next; },
      () => { if (current === next) current = committed; }
    );
    return next;
  }
  return {
    get: () => current || start(),
    refresh: () => start()
  };
}

export function selectBriefing(snapshot, topic) {
  const { feeds, results, forYou } = snapshot;
  const topics = topic === 'for-you' ? BRIEF_TOPICS : [topic];
  const relevant = feeds.map((feed, index) => ({ feed, result: results[index] }))
    .filter(({ feed }) => topics.some(name => Object.hasOwn(feed.topics, name)));
  if (!relevant.some(({ result }) => result.status === 'fulfilled')) throw relevant[0].result.reason;
  const unavailable = relevant.filter(({ result }) => result.status === 'rejected').map(({ feed }) => feed.label);
  if (topic === 'for-you') return { articles: forYou, unavailable };
  return { articles: mergeBriefing(topicGroups(feeds, results, topics), 15, forYou), unavailable };
}
