import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { describe, expect, it, vi } from "vitest";
import { z } from "zod";
import { rejectUnknownParams } from "../src/strict.js";

describe("rejectUnknownParams", () => {
  it("fails a call carrying an undeclared parameter instead of dropping it", async () => {
    const handler = vi.fn(async () => ({ content: [{ type: "text" as const, text: "ok" }] }));
    const server = rejectUnknownParams(new McpServer({ name: "t", version: "0" }));
    server.registerTool("make", { inputSchema: { title: z.string() } }, handler);
    const [a, b] = InMemoryTransport.createLinkedPair();
    const client = new Client({ name: "c", version: "0" });
    await Promise.all([server.connect(a), client.connect(b)]);

    const bad = await client.callTool({ name: "make", arguments: { title: "x", body_file: "/f" } });
    expect(bad.isError).toBe(true);
    expect(JSON.stringify(bad.content)).toContain("body_file");
    expect(handler).not.toHaveBeenCalled();

    const good = await client.callTool({ name: "make", arguments: { title: "x" } });
    expect(good.isError).toBeFalsy();
    expect(handler).toHaveBeenCalledOnce();
  });
});
