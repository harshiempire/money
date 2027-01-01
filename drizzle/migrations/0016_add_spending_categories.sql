INSERT INTO "category" ("id", "user_id", "name", "kind")
SELECT gen_random_uuid()::text, "user"."id", defaults.name, 'spend'::"category_kind"
FROM "user"
CROSS JOIN (VALUES ('Health'), ('Religious'), ('Gifts'), ('Personal care')) AS defaults(name)
ON CONFLICT ("user_id", "name") DO NOTHING;
