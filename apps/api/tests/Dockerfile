# WAKATNET — conteneur de test de l'API (ticket 02 de la phase 2). Contexte de construction :
# la racine du dépôt (lockfile npm de l'espace de travail). Node 22 officiel, même empreinte
# que radius/tests/Dockerfile.testeur (le paquet Ubuntu ne retire pas les types TypeScript).
FROM node:22.23.4-bookworm-slim@sha256:5ec23b7c622b00547753bc6ffd78085dd868a68aeb41c8e0a1418f033e13d96d
WORKDIR /depot
COPY package.json package-lock.json ./
COPY apps/api/package.json apps/api/package.json
COPY apps/dashboard/package.json apps/dashboard/package.json
RUN npm ci --no-audit --no-fund
COPY packages/payments packages/payments
COPY apps/api apps/api
# Page de connexion du hotspot, testée par tests/login.test.ts.
COPY routeros/hotspot routeros/hotspot
WORKDIR /depot/apps/api
RUN npx prisma generate
USER node
CMD ["sleep", "infinity"]
