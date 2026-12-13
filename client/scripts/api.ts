// Ad-hoc relayer API call: node client/scripts/api.ts GET /health | POST /stops/<id>/retire ['{"json":1}']
import { call } from "../src/relayer-api.ts";
const [method, path, body] = process.argv.slice(2);
console.log(JSON.stringify(await call(method as "GET" | "POST", path, body ? JSON.parse(body) : undefined)).slice(0, 1500));
