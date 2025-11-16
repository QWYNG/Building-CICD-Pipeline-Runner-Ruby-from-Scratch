# frozen_string_literal: true

require 'open3'

class Job
  attr_reader :name, :image, :script, :stage

  def initialize(name:, config:)
    @name = name
    @image = config['image'] || 'ruby:latest'
    @script = config['script'] || []
    @stage = config['stage'] || 'test'
  end

  def inspect
    "Job: #{@name}, Stage: #{@stage}"
  end
end

class JobExecutor
  attr_reader :workspace

  def initialize(workspace)
    @workspace = workspace
  end

  def run(job)
    puts('=' * 20)
    puts("[#{job.name}] Starting job...")
    puts("[#{job.name}] Using image: #{job.image}")
    puts("[#{job.name}] Stage: #{job.stage}")
    puts('=' * 20)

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
    @jobs = parse_jobs
    @stages = @config['stages'] || ['test']
  end

  def load_config
    require 'yaml'
    YAML.load_file(@config_file)
  end

  def parse_jobs
    jobs = []
    @config.each do |job_name, job_config|
      jobs << Job.new(name: job_name, config: job_config) if job_name != 'stages' && job_config.is_a?(Hash)
    end

    jobs
  end

  def group_jobs_by_stage
    stage = Hash.new { |h, k| h[k] = [] }
    @jobs.each do |job|
      stage[job.stage] << job
    end

    stage
  end

  def run(workspace = '.')
    puts "Starting pipeline from #{@config_file}"
    puts "Pipeline Stages: #{@stages.join(' -> ')}"
    puts "Found #{@jobs.size} jobs."

    stages_with_jobs = group_jobs_by_stage

    @stages.each do |stage|
      stage_jobs = stages_with_jobs[stage]
      next if stage_jobs.empty?

      puts "Stage: #{stage} - Running #{stage_jobs.size} job(s)"

      if stage_jobs.size == 1
        executor = JobExecutor.new(workspace)
        success = executor.run(jobs[0])
        unless success
          puts "Pipeline stopped due to job failure: #{job.name}"
          return false
        end
      else
        result_port = Ractor::Port.new

        stage_jobs.map do |job|
          Ractor.new(job, workspace, result_port) do |j, ws, result_port|
            result_port << JobExecutor.new(ws).run(j)
          end
        end

        results = stage_jobs.size.times.map do
          result_port.receive
        end

        unless results.all?
          puts "Pipeline stopped due to job failure in stage: #{stage}"
          return false
        end
      end
    end

    puts 'Pipeline completed successfully.'
    true
  end
end

if ARGV.empty?
  puts 'Usage: ruby ci_cd.rb <config_file>'
  exit 1
end

pipeline = Pipeline.new(ARGV[0])
success = pipeline.run
exit(success ? 0 : 1)
