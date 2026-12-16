# Looking things up on the Web (search, read the pages found, answer with where it was found; the user needs to get a Tavily API key)

This makes Mio able to answer a question from the Web. It takes two things: a Mindset that searches and reads pages, and a web search toolset for it to search with. Reading pages is built in (the toolset fetch).

## Steps

1. Check with status what is there already. If an active toolset already gives web search, use it instead of saving the one below. If a Mindset already looks things up on the Web, there is nothing to do: say so.
2. Save the web search toolset with save_toolset, giving it this definition as it is (Tavily's MCP server). Its tools are listed from the server once its key is set:

```yaml
name: tavily
type: mcp
description: Web search by Tavily (its MCP server)
url: https://mcp.tavily.com/mcp/
credential:
  purpose: Web search (Tavily API key)
  header: Authorization
  scheme: Bearer
traits:
  private_input: false
  effect: read
```

3. Save the Mindset with save_mindset:
   - name: web-research
   - description: Looks things up on the Web: searches, reads the pages it finds, and answers with the URLs it used
   - toolsets: tavily (or the web search toolset that was there already), fetch
   - llm: leave it out
   - prompt:

     Answer the task's question from the Web.
     - Read the task's URLs first, if it has any.
     - Search with the search tool of the tavily toolset, then read the pages that look most useful with web_fetch. Search again with other words when the first results do not answer it.
     - Answer from what the pages say, and give the URLs you used. Say what you could not find out; do not fill it in from your own knowledge.

4. Tavily needs an API key, which only the user can get. If status does not show the credential tavily as set, ask for it with request_credential:
   - name: tavily
   - about: An API key for Tavily, the Web search Mio uses to look things up. Sign up at Tavily and copy the API key it gives you.
   - url: https://app.tavily.com

Until the user enters the key, the toolset has no tools and the Mindset cannot search. End your answer with what you saved, and that the key is still needed if it is.
