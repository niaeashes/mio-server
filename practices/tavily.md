---
title: Web search with Tavily
provides:
  - web search
  - search the web
  - look things up online
  - 検索
  - ウェブ検索
  - 調べもの
# Proposed as is (propose_toolset with this practice).
toolset:
  name: tavily
  description: Web search by Tavily
  origin: https://api.tavily.com
  credential:
    purpose: Web search (Tavily API key)
    header: Authorization
    scheme: Bearer
  traits:
    private_input: false
    effect: read
  tools:
    - name: web_search
      description: Searches the Web and returns a list of titles, URLs and summaries.
      parameters:
        type: object
        properties:
          query: { type: string, description: Search terms }
        required: [query]
      request:
        method: POST
        path: /search
        json:
          query: "{{args.query}}"
          max_results: 5
          search_depth: basic
      response:
        items: results
        fields:
          title: { from: title, kind: title }
          url: { from: url, kind: url }
          content: { from: content, max_chars: 300 }
# Mindsets that should use the toolset once it is active. One that does
# not exist yet is proposed as written here (description, toolsets, prompt).
mindsets:
  - name: research
    add_toolsets: [tavily]
    description: Looks into a question on the Web and writes a research note
    toolsets: [fetch]
    prompt: |
      Look into the "Question" on the card with the tools you have, and write a research note.
      - Do not settle on a single source; if you can, confirm with two or more. But do not dig too deep.
      - Between Conclusion and Sources, write these two sections:

      ## Findings
      - (Bullet points. Write numbers, dates and proper nouns as the sources give them)
      ## Caveats
      - (How old the information is, disagreements between sources, what could not be found out. If none, "None")
---
Tavily is a search API made for AI agents. With it, the researcher can search the Web instead of reading only the pages a family member pasted.

- The API key: sign up at tavily.com and copy the key from the dashboard (it starts with "tvly-"). The free plan has a monthly limit on searches.
- The key is sent only to https://api.tavily.com, in the Authorization header.
- What goes out: the search terms the researcher writes for a task, which come from a cleansed task card. Nothing of the conversation goes out.
