"""One conversation with the gateway through the official MCP Python client.

Its "auto" mode first tries the newest protocol, which this server does not
offer, and must then fall back to the one it does.
"""

import httpx2
from mcp import Client, ClientSession
from mcp.client.streamable_http import streamable_http_client


async def run(url, key, query):
    async with httpx2.AsyncClient(headers={"Authorization": "Bearer " + key}, timeout=20) as http:
        async with streamable_http_client(url, http_client=http) as streams:
            async with ClientSession(streams[0], streams[1]) as session:
                await session.initialize()
                tools = await session.list_tools()
                result = await session.call_tool("knowledge_search", {"query": query})
        async with Client(streamable_http_client(url, http_client=http)) as client:
            again = await client.call_tool("knowledge_search", {"query": query})
    assert again.content[0].text == result.content[0].text
    return {"tools": [tool.name for tool in tools.tools], "text": result.content[0].text}
