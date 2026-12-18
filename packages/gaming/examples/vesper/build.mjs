import { readFileSync, writeFileSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
process.chdir(fileURLToPath(new URL('.', import.meta.url)))
const read = (name) => readFileSync(name, 'utf8')
const level = JSON.parse(
  execFileSync('../../../../bin/ec', ['run', 'score.ec'], { encoding: 'utf8' }),
)
const script =
  'const level = ' +
  JSON.stringify(level) +
  '\n' +
  read('loom.js') +
  '\n' +
  read('view.js')
const html = read('play.html')
  .replace('/*player*/', () => script)
  .replace(
    'eb-garamond-latin-500-normal.woff2',
    'data:font/woff2;base64,' +
      readFileSync('eb-garamond-latin-500-normal.woff2').toString('base64'),
  )
  .replace(
    '</html>',
    () => '<!--' + read('EB-Garamond-LICENSE.txt') + '--></html>',
  )
  .replace(
    /(works|glen|pass)\.webp/g,
    (name) => 'data:image/webp;base64,' + readFileSync(name).toString('base64'),
  )
writeFileSync(process.argv[2] || '/tmp/Vesper.html', html)
