# Looking things up on the Web (search, read the pages found, answer with where it was found; the user needs to get an API key for the web search service)

This makes Mio able to answer a question from the Web. It takes two things: a Mindset that searches and reads pages, and a web search toolset for it to search with. Reading pages is built in (the toolset fetch).

## Steps

1. Check with status what is there already. If an active toolset already gives web search, use it instead of saving one below, and go on to step 4. If a Mindset already looks things up on the Web, there is nothing to do: say so.
2. Ask the users which web search service to use, with ask_user, unless the task names one already. Tell them what each is and what it costs, and recommend Tavily: it starts free without a card, and its summaries answer most questions without reading many pages.
   - Tavily: a search made for AI; answers with summaries of the pages. Free for 1,000 searches a month, no card needed.
   - Exa: a search made for AI that finds pages by meaning; answers with the start of each page's text. $10 of free credit a month (about 800 searches), no card needed.
   - Brave Search: an ordinary web search with its own index; answers with short snippets. $5 of free credit a month (about 1,000 searches), but signing up needs a credit card.

   If they leave it to you, take Tavily. If they do not want any of them, save nothing and end saying so.
3. Save the toolset of the service chosen with save_toolset, giving it the definition below as it is. Save only that one.

   tavily (Tavily's MCP server; its tools are listed from the server once its key is set):

```yaml
name: tavily
type: mcp
description: Web search by Tavily (its MCP server)
url: https://mcp.tavily.com/mcp/
credential:
  purpose: Web search (Tavily API key)
  header: Authorization
  scheme: Bearer
ops: [external_query]
```

   exa (Exa's search API):

```yaml
name: exa
description: Web search by Exa
origin: https://api.exa.ai
credential:
  purpose: Web search (Exa API key)
  header: x-api-key
  scheme: null
ops: [external_query]
tools:
  - name: exa_search
    description: Searches the Web and returns a list of titles, URLs and the start of each page's text.
    parameters:
      type: object
      properties:
        query: { type: string, description: What to look for, in words or as a question }
      required: [query]
    request:
      method: POST
      path: /search
      json:
        query: "{{args.query}}"
        type: auto
        numResults: 5
        contents:
          text: { maxCharacters: 1000 }
    response:
      items: results
      fields:
        title: { from: title, kind: title }
        url: { from: url, kind: url }
        published: publishedDate
        content: { from: text, max_chars: 300 }
```

   brave (Brave Search's web search API):

```yaml
name: brave
description: Web search by Brave Search
origin: https://api.search.brave.com
credential:
  purpose: Web search (Brave Search API key)
  header: X-Subscription-Token
  scheme: null
ops: [external_query]
tools:
  - name: brave_search
    description: Searches the Web and returns a list of titles, URLs and short snippets.
    parameters:
      type: object
      properties:
        query: { type: string, description: Search terms }
      required: [query]
    request:
      method: GET
      path: /res/v1/web/search
      query:
        q: "{{args.query}}"
        count: 5
        text_decorations: false
    response:
      items: web.results
      fields:
        title: { from: title, kind: title }
        url: { from: url, kind: url }
        age: age
        content: { from: description, max_chars: 300 }
```

4. Save the Mindset with save_mindset:
   - name: web-research
   - description: Looks things up on the Web: searches, reads the pages it finds, and answers with the URLs it used
   - tools: web_fetch
   - toolsets: the web search toolset (the one saved in step 3, or the one that was there already)
   - llm: leave it out
   - prompt:

     Answer the task's question from the Web.
     - Read the task's URLs first, if it has any.
     - Search with the search tool of the web search toolset, then read the pages that look most useful with web_fetch. Search again with other words when the first results do not answer it.
     - Answer from what the pages say, and give the URLs you used. Say what you could not find out; do not fill it in from your own knowledge.

5. The service needs an API key, which only the user can get. If read_mindsets shows web-research as usable, it is set up already: end saying Mio can look things up on the Web. If status shows the credential of the web search toolset as set, go on to step 6. Else ask for it with request_credential. It waits for the user, and its result says what they did: entered it, chose not to, or removed it. If they did not enter it, end saying the Web search is not set up, as no key was entered.
   - tavily:
     - name: tavily
     - about: An API key for Tavily, the Web search Mio uses to look things up. Sign up at Tavily and copy the API key it gives you.
     - url: https://app.tavily.com
   - exa:
     - name: exa
     - about: An API key for Exa, the Web search Mio uses to look things up. Sign up at Exa and create an API key in its dashboard.
     - url: https://dashboard.exa.ai/api-keys
   - brave:
     - name: brave
     - about: An API key for the Brave Search API, the Web search Mio uses to look things up. Sign up, choose a plan (it comes with free monthly credits, but asks for a card) and create an API key.
     - url: https://api-dashboard.search.brave.com

6. Try the toolset with try_toolset, as a job would use it:
   - First without tool: it lists its tools (Tavily's are listed from its server now).
   - Then call its search tool once with a plain question as its query (such as "What is the capital of France?").
7. Judge from what came back whether it works: a list of results with titles and URLs that bear on the question. Say so with set_toolset_status:
   - It works: works true. web-research can be used from now on.
   - The service refused the key (HTTP 401 or 403): ask for a new one with request_credential, replace true, as in step 5, then go back to step 6. Do this once; if it is refused again, say it does not work (works false, with why).
   - Anything else wrong (an error, nothing that bears on the question): works false, with why.
8. End with how it went: that Mio can now look things up on the Web, or that the Web search is not set up, and why.

Until you say it works, the toolset is not ready, and the Mindset is not used.
