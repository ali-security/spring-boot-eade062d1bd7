#!/usr/bin/env bash
# Fork-build preparation for the sealed build (runner checkout only; nothing here reaches the jar).
set -euo pipefail

# repo.spring.io answers HTTP 401 to anonymous requests, so the build cannot resolve from it:
# - settings.gradle: drop the repo.spring.io/release plugin repository and the
#   io.spring.ge.conventions 0.0.9 plugin that only it hosted (com.gradle.enterprise stays; it comes
#   from the Gradle plugin portal and backs the gradleEnterprise {} block).
# - buildSrc/build.gradle: drop the repo.spring.io/release repository; everything buildSrc needs
#   (including grolifant for asciidoctor-gradle-jvm) is on Maven Central / the plugin portal.
perl -0pi -e "s#\s*maven \{\s*url 'https://repo\.spring\.io/release'\s*\}##" settings.gradle
perl -0pi -e 's#\s*id "io\.spring\.ge\.conventions" version "[^"]*"##' settings.gradle
perl -0pi -e 's#\s*maven \{ url "https://repo\.spring\.io/release" \}##' buildSrc/build.gradle
if grep -n 'repo.spring.io/release\|io.spring.ge.conventions' settings.gradle; then
  echo "settings.gradle rewrite failed" >&2; exit 1
fi
if grep -n 'repo.spring.io' buildSrc/build.gradle; then
  echo "buildSrc/build.gradle rewrite failed" >&2; exit 1
fi


# Gradle prints nothing per test on success; this init script makes the log name every failed
# or skipped test, print a per-task pass/fail/skip summary, and then a skip report: one line per
# distinct skip reason, naming every skipped test that shares it.
cat > "${RUNNER_TEMP}/test-results.gradle" <<'EOF'
allprojects {
    tasks.withType(Test).configureEach { Test t ->
        t.filter.failOnNoMatchingTests = false
        // Extra test-JVM arguments for one matrix leg (SEAL_TEST_JVM_ARGS, set by the workflow).
        def extraJvmArgs = System.getenv('SEAL_TEST_JVM_ARGS')
        if (extraJvmArgs) t.jvmArgs(extraJvmArgs.tokenize(' '))
        t.testLogging {
            events "failed", "skipped"
            exceptionFormat "full"
        }
        // After the run, report every skipped test with its reason. Gradle writes JUnit 5 skips as a
        // bare <skipped/>, so the reason is resolved from the test source: condition annotations on
        // the method and the class (following "extends" to the declaring class, and expanding
        // project-local meta-annotations such as @TestWithJetty10), plus assumptions in the body.
        t.doLast {
            def xmlDir = t.reports.junitXml.outputLocation.get().asFile
            def srcDirs = t.project.hasProperty('sourceSets') ? t.project.sourceSets.test.allSource.srcDirs.findAll { it.isDirectory() } : []
            if (!xmlDir.isDirectory()) return
            def fileCache = [:]
            def findSource = { String simpleName ->
                if (fileCache.containsKey(simpleName)) return fileCache[simpleName]
                def found = null
                srcDirs.each { d -> if (found == null) d.eachFileRecurse { ff -> if (found == null && (ff.name == simpleName + '.java' || ff.name == simpleName + '.kt')) found = ff } }
                fileCache[simpleName] = found
                found
            }
            // Annotation lines directly above line idx (skipping javadoc/comments), minus plain @Test/@Override.
            def annotationsAbove = { List<String> lines, int idx ->
                def out = []
                int i = idx - 1
                while (i >= 0) {
                    def s = lines[i].trim()
                    if (s.startsWith('@') || s.startsWith('"') || s.startsWith(')') || s.startsWith('}')) {
                        out.add(0, s); i--
                    } else if (s.startsWith('//') || s.startsWith('*') || s.startsWith('/*')) {
                        i--
                    } else break
                }
                out.findAll { !(it ==~ /@(Test|Override|ParameterizedTest|MethodSource.*|ValueSource.*|EnumSource.*|CsvSource.*)/) }
            }
            // Expand project-local annotations (e.g. @TestWithJetty10) into their JUnit conditions.
            def expandMeta = { List<String> anns ->
                def extra = []
                anns.each { a ->
                    def m = a =~ /^@(\w+)/
                    if (!m.find()) return
                    def f = findSource(m.group(1))
                    if (f == null) return
                    def conds = f.readLines().collect { it.trim() }.findAll { it =~ /^@(Enabled|Disabled)\w*/ }
                    if (conds) extra << "@${m.group(1)} = ${conds.join(' ')}"
                }
                extra
            }
            def byReason = new LinkedHashMap<String, Map<String, List<String>>>()
            xmlDir.eachFileMatch(~/TEST-.*\.xml/) { f ->
                def doc = javax.xml.parsers.DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(f)
                def cases = doc.getElementsByTagName('testcase')
                (0..<cases.length).each { int ci ->
                    def tc = cases.item(ci)
                    def skips = tc.getElementsByTagName('skipped')
                    if (skips.length == 0) return
                    def cls = tc.getAttribute('classname')
                    def name = tc.getAttribute('name')
                    def msg = skips.item(0).getAttribute('message')
                    def simple = cls.tokenize('.').last().tokenize('$').last()
                    def src = findSource(simple)
                    def parts = []
                    if (msg) parts << "junit: ${msg}"
                    if (src) {
                        def lines = src.readLines()
                        int cidx = lines.findIndexOf { it =~ /\bclass\s+${java.util.regex.Pattern.quote(simple)}\b/ }
                        def classAnns = cidx >= 0 ? annotationsAbove(lines, cidx) : []
                        def mname = java.util.regex.Pattern.quote(name.replaceAll(/[(\[].*$/, ''))
                        def cur = src
                        def curLines = lines
                        int idx = -1
                        for (int depth = 0; depth < 6 && cur != null; depth++) {
                            idx = curLines.findIndexOf { it =~ /\b(void|fun)\s+${mname}\s*\(/ }
                            if (idx >= 0) break
                            def extLine = curLines.find { it =~ /\bextends\s+\w+/ }
                            String parent = extLine != null ? extLine.replaceAll(/.*\bextends\s+(\w+).*/, '$1') : null
                            cur = parent ? findSource(parent) : null
                            curLines = cur ? cur.readLines() : null
                        }
                        if (idx >= 0) {
                            def methodAnns = annotationsAbove(curLines, idx)
                            if (methodAnns) parts << "method (${cur.name}): ${methodAnns.join(' ')}"
                            parts.addAll(expandMeta(methodAnns))
                            def body = curLines.subList(idx, Math.min(curLines.size(), idx + 25))
                            int end = body.findIndexOf(1) { it =~ /^\s*(@Test|@ParameterizedTest|void |public |protected |private )/ }
                            if (end > 0) body = body.subList(0, end)
                            def assumptions = body.findAll { it =~ /(?i)assum/ }.collect { it.trim() }
                            if (assumptions) parts << "assumption: ${assumptions.join(' ')}"
                        }
                        if (classAnns) parts << "class ${simple}: ${classAnns.join(' ')}"
                        parts.addAll(expandMeta(classAnns))
                    }
                    def reason = parts ? parts.join(' | ') : 'no reason found in source'
                    def key = reason
                    def perClass = byReason.computeIfAbsent(key, { new LinkedHashMap<String, List<String>>() })
                    perClass.computeIfAbsent(simple, { new ArrayList<String>() }).add(name.toString())
                }
            }
            if (!byReason.isEmpty()) {
                println "SKIP REPORT ${t.path}: ${byReason.values().sum { m -> m.values().sum { it.size() } }} skipped test(s), ${byReason.size()} distinct reason(s)"
                byReason.each { reason, perClass ->
                    def n = perClass.values().sum { it.size() }
                    def tests = perClass.collect { c, ms -> "${c}: ${ms.join(', ')}" }.join('; ')
                    println "SKIPPED ${n} test(s) | reason: ${reason} | tests: ${tests}"
                }
            }
        }
        t.afterSuite { desc, result ->
            if (desc.parent == null) {
                println "TEST SUMMARY ${t.path}: ${result.resultType} - ${result.testCount} tests, " +
                        "${result.successfulTestCount} passed, ${result.failedTestCount} failed, " +
                        "${result.skippedTestCount} skipped"
            }
        }
    }
}
EOF
