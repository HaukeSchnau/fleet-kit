// Types for the few Node APIs the build scripts use, so type checking needs no npm
// packages. Replace with @types/node once the scripts need more of Node.
declare module "node:fs" {
  export function existsSync(path: string): boolean
  export function readdirSync(path: string): string[]
  export function readFileSync(path: string, encoding: "utf8"): string
  export function readFileSync(path: string): Uint8Array
  export function writeFileSync(path: string, data: string): void
  export function mkdirSync(path: string, options?: { recursive?: boolean }): void
  export function unlinkSync(path: string): void
  export function statSync(path: string): { isDirectory(): boolean }
}
declare module "node:child_process" {
  export function spawnSync(
    command: string,
    args: string[],
    options: { input?: string; encoding: "utf8"; maxBuffer?: number },
  ): { status: number | null; stdout: string; stderr: string; error?: Error }
}
declare module "node:crypto" {
  export function createHash(algorithm: "sha256"): { update(data: string | Uint8Array): { digest(encoding: "hex"): string } }
}
declare const process: {
  argv: string[]
  env: Record<string, string | undefined>
  exit(code?: number): never
}
interface ImportMeta {
  url: string
}
