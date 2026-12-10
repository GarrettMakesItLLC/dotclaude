import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z, type ZodRawShape } from "zod";

/**
 * Make every tool registered on `server` reject a parameter it does not declare.
 * The SDK's default object schema drops unknown keys, so a call passing one
 * (`body_file` to `pr_create`) succeeds without it.
 */
export function rejectUnknownParams(server: McpServer): McpServer {
  const register = server.registerTool.bind(server) as (...args: unknown[]) => unknown;
  server.registerTool = ((name: string, config: { inputSchema?: ZodRawShape }, cb: unknown) =>
    register(
      name,
      config.inputSchema ? { ...config, inputSchema: z.strictObject(config.inputSchema) } : config,
      cb,
    )) as typeof server.registerTool;
  return server;
}
