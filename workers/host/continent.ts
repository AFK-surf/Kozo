// Which Durable Object serves a request: one per continent, named after it, placed near it
// with a location hint. Never one per request or per workspace: each object is one VM.

/** The continents of `request.cf.continent`, each with the location hint of its object. */
export const CONTINENTS: Record<string, DurableObjectLocationHint> = {
  NA: 'enam',
  SA: 'sam',
  EU: 'weur',
  AS: 'apac',
  OC: 'oc',
  AF: 'afr',
};

/** Where a request without a continent (or from Antarctica) goes. */
export const DEFAULT_CONTINENT = 'NA';

export function continentOf(request: Request): string {
  const continent = (request as { cf?: { continent?: unknown } }).cf?.continent;
  return typeof continent === 'string' && continent in CONTINENTS ? continent : DEFAULT_CONTINENT;
}

