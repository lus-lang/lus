import { defineCollection, z } from "astro:content"
import { glob } from "astro/loaders"

const news = defineCollection({
  schema: z.object({
    title: z.string(),
    date: z.coerce.date(),
  }),
  loader: glob({ base: "./src/news/", pattern: "*.md" }),
})

const manual = defineCollection({
  schema: z.object({
    title: z.string(),
    order: z.number(),
    draft: z.boolean().optional(),
    icon: z.string().optional(),
    shortdesc: z.string().optional(),
    group: z.enum(["learn", "use", "library", "reference"]).optional(),
  }),
  loader: glob({ base: "./src/manual/", pattern: "*.mdx" }),
})

const paramSchema = z.object({
  name: z.string(),
  type: z.string().optional(),
  optional: z.boolean().optional(),
})

const returnSchema = z.object({
  type: z.string(),
  name: z.string().optional(),
})

const specSchema = z.object({
  name: z.string(),
  module: z.string().optional(),
  header: z.string().optional(),
  kind: z.enum(["function", "constant", "variable", "module", "type", "macro"]),
  since: z.string(),
  stability: z.enum(["stable", "unstable", "deprecated", "removed"]),
  origin: z.enum(["lua", "lus"]),
  params: z.array(paramSchema).optional(),
  vararg: z.boolean().optional(),
  returns: z.union([z.string(), z.array(returnSchema)]).optional(),
  type: z.string().optional(),
  value: z.union([z.string(), z.number()]).optional(),
  signature: z.string().optional(),
  receiver: z.string().optional(),
  deprecated_by: z.string().optional(),
  removed_in: z.string().optional(),
  replaced_by: z.string().optional(),
  drop_in: z.boolean().optional(),
  fastcall: z.boolean().optional(),
  /* pledges the call requires at runtime, e.g. ["fs:read", "load"];
     value-scoped checks keep their base name here, details in prose */
  pledges: z.array(z.string()).optional(),
})

const stdlib = defineCollection({
  schema: specSchema,
  loader: glob({ base: "../../spec/stdlib/", pattern: "**/*.md" }),
})

const capi = defineCollection({
  schema: specSchema,
  loader: glob({ base: "../../spec/capi/", pattern: "**/*.md" }),
})

export const collections = { news, manual, stdlib, capi }
