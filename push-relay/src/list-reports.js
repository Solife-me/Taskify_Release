import { RelayStore } from './store.js'

const store = new RelayStore({ dataDirectory: process.env.DATA_DIR ?? '/data' })
await store.load()
try {
  for (const report of store.reportsForOperator(Number(process.argv[2] ?? 50))) {
    console.log(JSON.stringify(report))
  }
} finally {
  store.close()
}
