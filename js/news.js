export const BRIEF_TOPICS = ['iran', 'middle-east', 'us-politics', 'ukraine', 'jordan', 'world', 'explore'];

export function arrangeNewsForDisplay(entries) {
  const featured = entries.filter(entry => entry.imageLoaded).slice(0, 3);
  const featuredSet = new Set(featured);
  return { featured, remaining: entries.filter(entry => !featuredSet.has(entry)) };
}

const iran = /\b(iran\w*|tehran)\b/i;
const middleEast = /\b(iran\w*|tehran|israel\w*|palestin\w*|gaza|leban\w*|syria\w*|yemen\w*|houthi\w*|saudi\w*|jordan\w*|amman|middle east)\b/i;
const usPolitics = /\b(trump|biden|white house|congress|senate|senator\w*|republican\w*|democrat\w*|united states|us president|american president)\b/i;
const ukraine = /\b(ukrain\w*|russia\w*|kremlin|putin|kyiv|moscow)\b/i;
const jordan = /\b(jordan\w*|amman)\b/i;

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
  { id: 'jordan-news', label: 'Jordan News', topics: { jordan: null } }
];

export function articlesForTopic(feed, articles, topic) {
  if (!Object.hasOwn(feed.topics, topic) || !Array.isArray(articles)) return [];
  const pattern = feed.topics[topic];
  return pattern ? articles.filter(article => pattern.test(`${article.title || ''} ${article.summary || ''}`)) : articles;
}

export function mergeBriefing(groups, limit = 9) {
  const remaining = groups.map(group => [...group]);
  const items = [];
  const seen = new Set();
  const counts = new Map();
  while (items.length < limit) {
    let added = false;
    for (const group of remaining) {
      let choice = -1;
      let lowest = Infinity;
      group.forEach((article, index) => {
        if (!article || !article.url || seen.has(article.url)) return;
        const count = counts.get(article.source) || 0;
        if (count < lowest) { choice = index; lowest = count; }
      });
      if (choice < 0) continue;
      const [article] = group.splice(choice, 1);
      seen.add(article.url);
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
  function start() {
    const next = Promise.allSettled(feeds.map(feed => requestFeed(feed.id))).then(results => {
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
  const excluded = new Set(forYou.flatMap(articleKeys));
  const groups = topicGroups(feeds, results, topics)
    .map(group => group.filter(article => !articleKeys(article).some(key => excluded.has(key))));
  return { articles: mergeBriefing(groups, 15), unavailable };
}
