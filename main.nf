nextflow.enable.dsl = 2

/*
 * Collect small, review-relevant result files from an ICA analysis without
 * passing BAM/CRAM files to copy tasks. The directory structure below each source folder is
 * retained in the delivery tree.
 */

def requireText(value, name) {
    def text = value?.toString()?.trim()
    if (!text) {
        error "Missing required parameter: --${name}"
    }
    return text
}

def safePathPart(value, name) {
    def text = requireText(value, name)
    if (!(text ==~ /[A-Za-z0-9][A-Za-z0-9._-]*/)) {
        error "--${name} may contain only letters, numbers, '.', '_' and '-'"
    }
    return text
}

params.input_dir = ''
params.germline_input_dir = ''
params.outdir    = 'out'
params.delivery_root = 'production'
params.category  = 'wgs'
params.run_name  = ''

def isSelectedResult(String relativePath) {
    def normalized = relativePath.replace('\\', '/')
    def parts = normalized.tokenize('/')
    def filename = parts[-1].toLowerCase()

    // ICA execution logs are not part of the scientific delivery.
    if (parts[0] == 'ica_logs') {
        return false
    }

    // The complete DRAGEN HTML report, including its assets, is retained.
    if (parts[0] == 'reports') {
        return true
    }

    // Only the two useful DRAGEN run summaries are retained as JSON.
    if (parts.size() == 1 && filename in ['summary.json', 'passfail.json']) {
        return true
    }

    return filename ==~ /.*\.(json|vcf|tsv|csv)(\.gz)?$/
}

def germlinePath(String relative) {
    def slash = relative.lastIndexOf('/')
    def basename = relative.substring(slash + 1)
    def dot = basename.lastIndexOf('.')
    if (dot > 0 && basename.toLowerCase().endsWith('.gz')) {
        def innerDot = basename.lastIndexOf('.', dot - 1)
        if (innerDot > 0) dot = innerDot
    }
    if (dot <= 0) dot = basename.length()
    return relative.substring(0, slash + 1) + basename.substring(0, dot) +
        '_germline' + basename.substring(dot)
}

def shellQuote(String value) {
    return "'" + value.replace("'", "'\"'\"'") + "'"
}

def selectResults(String inputText, String paramName, String origin) {
    def root = file(inputText, checkIfExists: true).toAbsolutePath().normalize()
    if (!root.isDirectory()) {
        error "--${paramName} must point to a directory: ${inputText}"
    }
    log.info "[ica-wgs-delivery] Scanning ${origin}: ${root}"
    Channel.fromPath("${inputText}/**/*", type: 'file', hidden: false,
                     followLinks: true, checkIfExists: false)
        .map { source ->
            def relative = root.relativize(source.toAbsolutePath().normalize()).toString().replace('\\', '/')
            tuple(relative, source)
        }
        .filter { relative, source -> isSelectedResult(relative) }
        .map { relative, source ->
            def target = origin == 'germline' ? germlinePath(relative) : relative
            def size = source.size()
            log.info "[ica-wgs-delivery] SELECT ${origin}: ${relative} -> ${target} (${size} bytes)"
            tuple(relative, target, size, source)
        }
        .ifEmpty { error "No delivery files found below --${paramName}: ${inputText}" }
}

process COPY_SELECTED_FILE {
    container 'public.ecr.aws/lts/ubuntu:22.04'

    tag "${target_path}"

    publishDir {
        def parent = target_path.contains('/')
            ? target_path.substring(0, target_path.lastIndexOf('/'))
            : ''
        "${params.outdir}/${params.delivery_root}/${params.category}/${params.run_name}${parent ? '/' + parent : ''}"
    }, mode: 'copy', overwrite: false, saveAs: { filename -> filename.tokenize('/')[-1] }

    input:
    tuple val(relative_path), val(target_path), val(source_size), path(source_file)

    output:
    tuple val(relative_path), val(target_path), val(source_size), path('selected/*'), emit: copied

    script:
    def sourceArg = shellQuote(source_file.toString())
    def targetArg = shellQuote("selected/${target_path.tokenize('/')[-1]}")
    """
    echo '[ica-wgs-delivery] COPY task started'
    mkdir -p selected
    cp -L -- ${sourceArg} ${targetArg}
    echo '[ica-wgs-delivery] COPY task completed'
    """
}

process WRITE_MANIFEST {
    container 'public.ecr.aws/lts/ubuntu:22.04'

    tag "${params.delivery_root}/${params.category}/${params.run_name}"

    publishDir "${params.outdir}/${params.delivery_root}/${params.category}/${params.run_name}",
        mode: 'copy', overwrite: false

    input:
    val copied_files

    output:
    path 'delivery_manifest.tsv'

    script:
    def fileCount = copied_files.size()
    def rows = copied_files
        .sort { a, b -> a[1] <=> b[1] }
        .collect { row ->
            def relative = row[0]
            def target = row[1]
            def size = row[2]
            "${relative}\t${params.delivery_root}/${params.category}/${params.run_name}/${target}\t${size}"
        }
        .join('\n')

    """
    echo '[ica-wgs-delivery] MANIFEST files=${fileCount}'
    printf '%s\n' 'source_relative_path\tdelivery_relative_path\tsize_bytes' > delivery_manifest.tsv
    cat >> delivery_manifest.tsv <<'MANIFEST_ROWS'
    ${rows}
    MANIFEST_ROWS
    """
}

workflow {
    def inputText = requireText(params.input_dir, 'input_dir')
    params.delivery_root = safePathPart(params.delivery_root, 'delivery_root')
    params.category = safePathPart(params.category, 'category')
    params.run_name = safePathPart(params.run_name, 'run_name')

    log.info "[ica-wgs-delivery] START"
    log.info "[ica-wgs-delivery] run_name=${params.run_name}"
    log.info "[ica-wgs-delivery] delivery_root=${params.delivery_root}"
    log.info "[ica-wgs-delivery] category=${params.category}"
    log.info "[ica-wgs-delivery] outdir=${params.outdir}"
    log.info "[ica-wgs-delivery] target=${params.outdir}/${params.delivery_root}/${params.category}/${params.run_name}"
    def germlineText = params.germline_input_dir?.toString()?.trim()
    def selected = selectResults(inputText, 'input_dir', 'somatic')
    if (germlineText) {
        selected = selected.mix(selectResults(germlineText, 'germline_input_dir', 'germline'))
    }

    // Validate all destination paths before submitting any copy task.
    checked = selected.collect(flat: false).flatMap { entries ->
        def seen = ['delivery_manifest.tsv'] as Set
        entries.each { entry ->
            if (!seen.add(entry[1])) error "Duplicate delivery path: ${entry[1]}"
        }
        entries
    }
    COPY_SELECTED_FILE(checked)
    copied_for_manifest = COPY_SELECTED_FILE.out.copied.map { rel, target, size, copied ->
        log.info "[ica-wgs-delivery] COPIED ${rel} -> ${target} (${size} bytes)"
        tuple(rel, target, size)
    }
    // Preserve each [relative_path, size] tuple. Nextflow collect() flattens
    // list-like values by default, which would mix paths and Long values.
    WRITE_MANIFEST(copied_for_manifest.collect(flat: false))
}

workflow.onComplete {
    log.info "[ica-wgs-delivery] FINISH status=${workflow.success ? 'SUCCESS' : 'FAILED'}"
    log.info "[ica-wgs-delivery] duration=${workflow.duration}"
    if (workflow.errorMessage) {
        log.error "[ica-wgs-delivery] error=${workflow.errorMessage}"
    }
}
