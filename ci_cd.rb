# frozen_string_literal: true

require 'open3'
require 'fileutils'

def get_current_branch
  result, status = Open3.capture2('git rev-parse --abbrev-ref HEAD')
  if status.success?
    result.strip
  else
    'unknown'
  end
rescue StandardError
  'unknown'
end

def substitute_variables(text, variables)
  variables.each do |key, value|
    text = text.gsub("${#{key}}", value)
  end

  text
end

class Job
  attr_reader :name, :image, :script, :stage, :artifacts, :needs, :only

  def initialize(name:, config:, global_variables:)
    @name = name
    @image = config['image'] || 'ruby:latest'
    @script = config['script'] || []
    @stage = config['stage'] || 'test'
    @artifacts = (config['artifacts'] || {})['paths'] || []
    @needs = config['needs'] || []
    @only = config['only'] || []

    variables = global_variables || {}
    @image = substitute_variables(@image, variables)
    @script = @script.map { |line| substitute_variables(line, variables) }
  end

  def should_run?(branch)
    return true if @only.empty?

    @only.include?(branch)
  end

  def inspect
    "Job: #{@name}, Stage: #{@stage}"
  end
end

class ArtifactManager
  def initialize(workspace)
    @workspace = workspace
    @artifact_dir = Pathname.new(@workspace) / 'artifacts'
    Dir.mkdir(@artifact_dir) unless Dir.exist?(@artifact_dir)
  end

  def save_artifacts(job, artifact_paths)
    return if artifact_paths.empty?

    job_artifact_dir = @artifact_dir / job.name
    Dir.mkdir(job_artifact_dir) unless Dir.exist?(job_artifact_dir)

    artifact_paths.each do |path|
      source_path = File.join(@workspace, path)

      if File.exist?(source_path)
        dest_path = File.join(job_artifact_dir, path)
        system("cp -r #{source_path} #{dest_path}/")
        puts("[#{job.name}] Saved artifact: #{path}")
      else
        puts("[#{job.name}] Warning: Artifact not found for saving: #{path}")
      end
    end
  end

  def load_artifacts(job_names)
    job_names.each do |job_name|
      job_artifact_dir = @artifact_dir / job_name
      next unless Dir.exist?(job_artifact_dir)

      Dir.glob("#{job_artifact_dir}/**/*").each do |artifact|
        artifact_path = Pathname.new(artifact)
        next if artifact_path.directory?

        # relative_path = artifact_path.relative_path_from(job_artifact_dir)すると
        # 'Pathname#relative_path_from': : can not access non-shareable objects in constant Pathname::SAME_PATHS by non-main ractor. (Ractor::IsolationError)can not access non-shareable objects in constant Pathname::SAME_PATHS by non-main ractor. (Ractor::IsolationError)
        relative_path = artifact.delete_prefix("#{job_artifact_dir}/")
        dest_path = File.join(@workspace, relative_path)

        FileUtils.mkdir_p(File.dirname(dest_path))
        FileUtils.cp(artifact, dest_path)
        puts("[#{job_name}] Loaded artifact: #{relative_path}")
      end
    end
  end

  def cleanup
    FileUtils.rm_rf(@artifact_dir) if @artifact_dir.exist?
  end
end

class JobExecutor
  attr_reader :workspace

  def initialize(workspace, artifact_manager)
    @workspace = workspace
    @artifact_manager = artifact_manager
  end

  def run(job)
    puts("[#{job.name}] Starting job...")
    if job.needs.any?
      puts("[#{job.name}] Loading artifacts from dependencies: #{job.needs.join(', ')}")
      @artifact_manager.load_artifacts(job.needs)
    end

    puts("[#{job.name}] Using image: #{job.image}")
    puts("[#{job.name}] Stage: #{job.stage}")

    script = job.script.join(' && ')

    cmd = [
      'docker', 'run', '--rm',
      '-v', "#{@workspace}:/workspace",
      '-w', '/workspace',
      job.image,
      'sh', '-c', script
    ]

    Open3.popen2e(*cmd) do |_stdin, stdout_stderr, wait_thread|
      stdout_stderr.each do |line|
        puts("[#{job.name}] #{line}")
      end

      exit_status = wait_thread.value
      if exit_status.success?
        if job.artifacts.any?
          puts("[#{job.name}] Saving artifacts: #{job.artifacts.join(', ')}")
          @artifact_manager.save_artifacts(job, job.artifacts)
        end

        puts("[#{job.name}] Job completed successfully.")
        return true
      else
        puts("[#{job.name}] Job failed with status: #{exit_status.exitstatus}")
        return false
      end
    rescue Exception => e
      puts("[#{job.name}] Error: #{e}")
    end
  end
end

class Pipeline
  attr_reader :config_file, :config, :jobs, :stages

  def initialize(config_file)
    @config_file = config_file
    @config = load_config
    @variables = @config['variables'] || {}
    @stages = @config['stages'] || ['test']
    @current_branch = get_current_branch
    @jobs = parse_jobs
  end

  def load_config
    require 'yaml'
    YAML.load_file(@config_file)
  end

  def parse_jobs
    jobs = []
    @config.each do |job_name, job_config|
      if job_name != 'stages' && job_name != 'variables' && job_config.is_a?(Hash)
        jobs << Job.new(name: job_name, config: job_config,
                        global_variables: @variables)
      end
    end

    jobs
  end

  def topological_sort(jobs)
    execution_order = []
    job_map = jobs.map { |job| [job.name, job] }.to_h
    in_degree = jobs.map { |job| [job.name, 0] }.to_h
    adjacency = Hash.new { |h, k| h[k] = [] }

    jobs.each do |job|
      job.needs.each do |dep|
        adjacency[dep] << job.name if job_map.key?(dep)
        in_degree[job.name] += 1 if job_map.key?(dep)
      end
    end

    queue = in_degree.select { |_, degree| degree.zero? }.keys

    while queue.any?
      current = queue
      execution_order << current.map { |job_name| job_map[job_name] }
      queue = []

      current.each do |job_name|
        adjacency[job_name].each do |neighbor|
          in_degree[neighbor] -= 1
          queue << neighbor if in_degree[neighbor].zero?
        end
      end
    end

    raise 'Cyclic dependency detected in job definitions.' if execution_order.flatten.size != jobs.size

    execution_order
  end

  def group_jobs_by_stage
    stages = Hash.new { |h, k| h[k] = [] }
    @jobs.each do |job|
      stages[job.stage] << job if job.should_run?(get_current_branch)
    end

    stages
  end

  def run(workspace = '.')
    puts '=' * 40
    puts "Starting pipeline from #{@config_file}"
    puts "Pipeline Stages: #{@stages.join(' -> ')}"
    puts "Found #{@jobs.size} jobs."
    puts '=' * 40

    stages_with_jobs = group_jobs_by_stage
    pipeline_start = Time.now
    artifact_manager = ArtifactManager.new(workspace)

    @stages.each do |stage|
      stage_jobs = stages_with_jobs[stage]
      next if stage_jobs.empty?

      puts('=' * 40)
      puts "Stage: #{stage} - Running #{stage_jobs.size} job(s)"
      puts('=' * 40)

      begin
        execution_batches = topological_sort(stage_jobs)
      rescue StandardError => e
        puts "Error in job dependencies: #{e.message}"
        return false
      end

      execution_batches.map do |jobs|
        result_port = Ractor::Port.new

        jobs.each do |job|
          Ractor.new(job, workspace, result_port, artifact_manager) do |j, ws, result_port, artifact_manager|
            result_port << [j, JobExecutor.new(ws, artifact_manager).run(j)]
          end
        end

        results = jobs.size.times.map do
          result_port.receive
        end

        failed_jobs = results.reject { |_, success| success }
        if failed_jobs.any?
          puts "Jobs failed at stage #{stage}: #{failed_jobs.map { |j, _| j.name }.join(', ')}"
          return false
        end
      end
    end

    puts('=' * 40)
    puts 'Pipeline completed successfully.'
    puts "Total time: #{Time.now - pipeline_start} seconds"
    puts "Jobs executed: #{@jobs.size}"
    puts('=' * 40)

    true
  ensure
    artifact_manager.cleanup
  end
end

if ARGV.empty?
  puts 'Usage: ruby ci_cd.rb <config_file>'
  exit 1
end

pipeline = Pipeline.new(ARGV[0])
success = pipeline.run
exit(success ? 0 : 1)
