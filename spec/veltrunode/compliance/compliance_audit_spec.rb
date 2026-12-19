# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'yaml'
require 'tmpdir'
require 'stringio'
require 'veltrunode'

RSpec.describe Veltrunode::Compliance do
  let(:compliant_template) do
    {
      'AWSTemplateFormatVersion' => '2010-09-09',
      'Resources' => {
        'AppBucket' => {
          'Type' => 'AWS::S3::Bucket',
          'Properties' => {
            'BucketEncryption' => {
              'ServerSideEncryptionConfiguration' => [
                { 'ServerSideEncryptionByDefault' => { 'SSEAlgorithm' => 'aws:kms' } }
              ]
            },
            'PublicAccessBlockConfiguration' => {
              'BlockPublicAcls' => true,
              'BlockPublicPolicy' => true,
              'IgnorePublicAcls' => true,
              'RestrictPublicBuckets' => true
            }
          }
        },
        'DataFileSystem' => {
          'Type' => 'AWS::EFS::FileSystem',
          'Properties' => {
            'Encrypted' => true,
            'KmsKeyId' => 'arn:aws:kms:ap-northeast-1:123456789012:key/1234abcd'
          }
        },
        'JobsDlq' => {
          'Type' => 'AWS::SQS::Queue',
          'Properties' => {
            'KmsMasterKeyId' => 'alias/aws/sqs'
          }
        },
        'WorkerLogGroup' => {
          'Type' => 'AWS::Logs::LogGroup',
          'Properties' => {
            'LogGroupName' => '/aws/lambda/worker',
            'RetentionInDays' => 365,
            'KmsKeyId' => 'arn:aws:kms:ap-northeast-1:123456789012:key/1234abcd'
          }
        },
        'WorkerFunction' => {
          'Type' => 'AWS::Lambda::Function',
          'Properties' => {
            'FunctionName' => 'worker',
            'KmsKeyArn' => 'arn:aws:kms:ap-northeast-1:123456789012:key/1234abcd',
            'Environment' => {
              'Variables' => {
                'DB_PASSWORD' => '{{resolve:secretsmanager:/prod/db:SecretString:password}}'
              }
            }
          }
        },
        'WorkerRole' => {
          'Type' => 'AWS::IAM::Role',
          'Properties' => {
            'AssumeRolePolicyDocument' => {
              'Version' => '2012-10-17',
              'Statement' => [
                {
                  'Effect' => 'Allow',
                  'Principal' => { 'Service' => 'lambda.amazonaws.com' },
                  'Action' => 'sts:AssumeRole'
                }
              ]
            },
            'Policies' => [
              {
                'PolicyName' => 'MinimalAccess',
                'PolicyDocument' => {
                  'Version' => '2012-10-17',
                  'Statement' => [
                    {
                      'Effect' => 'Allow',
                      'Action' => %w[s3:GetObject s3:PutObject],
                      'Resource' => 'arn:aws:s3:::app-bucket/*'
                    }
                  ]
                }
              }
            ]
          }
        },
        'PrivateSecurityGroup' => {
          'Type' => 'AWS::EC2::SecurityGroup',
          'Properties' => {
            'GroupDescription' => 'Internal EFS SG',
            'SecurityGroupIngress' => [
              {
                'IpProtocol' => 'tcp',
                'FromPort' => 2049,
                'ToPort' => 2049,
                'SourceSecurityGroupId' => 'sg-0123456789abcdef0'
              }
            ]
          }
        },
        'WorkerUrl' => {
          'Type' => 'AWS::Lambda::Url',
          'Properties' => {
            'AuthType' => 'AWS_IAM'
          }
        }
      }
    }
  end

  let(:non_compliant_template) do
    {
      'AWSTemplateFormatVersion' => '2010-09-09',
      'Resources' => {
        'InsecureBucket' => {
          'Type' => 'AWS::S3::Bucket',
          'Properties' => {
            'AccessControl' => 'PublicRead'
          }
        },
        'UnencryptedEfs' => {
          'Type' => 'AWS::EFS::FileSystem',
          'Properties' => {
            'Encrypted' => false
          }
        },
        'UnencryptedQueue' => {
          'Type' => 'AWS::SQS::Queue',
          'Properties' => {}
        },
        'ApiFunction' => {
          'Type' => 'AWS::Lambda::Function',
          'Properties' => {
            'FunctionName' => 'api',
            'Environment' => {
              'Variables' => {
                'DB_PASSWORD' => 'hardcoded-secret-123'
              }
            }
          }
        },
        'UnboundedLogGroup' => {
          'Type' => 'AWS::Logs::LogGroup',
          'Properties' => {
            'LogGroupName' => '/aws/lambda/other'
          }
        },
        'HttpApiStage' => {
          'Type' => 'AWS::ApiGatewayV2::Stage',
          'Properties' => {
            'StageName' => '$default'
          }
        },
        'OverPrivilegedRole' => {
          'Type' => 'AWS::IAM::Role',
          'Properties' => {
            'ManagedPolicyArns' => ['arn:aws:iam::aws:policy/AdministratorAccess'],
            'AssumeRolePolicyDocument' => {
              'Version' => '2012-10-17',
              'Statement' => [
                {
                  'Effect' => 'Allow',
                  'Principal' => '*',
                  'Action' => 'sts:AssumeRole'
                }
              ]
            },
            'Policies' => [
              {
                'PolicyName' => 'WideOpen',
                'PolicyDocument' => {
                  'Version' => '2012-10-17',
                  'Statement' => [
                    {
                      'Effect' => 'Allow',
                      'Action' => ['s3:*', 'iam:PassRole'],
                      'Resource' => '*'
                    }
                  ]
                }
              }
            ]
          }
        },
        'PublicSecurityGroup' => {
          'Type' => 'AWS::EC2::SecurityGroup',
          'Properties' => {
            'GroupDescription' => 'Open SSH/EFS',
            'SecurityGroupIngress' => [
              {
                'IpProtocol' => 'tcp',
                'FromPort' => 22,
                'ToPort' => 22,
                'CidrIp' => '0.0.0.0/0'
              }
            ]
          }
        },
        'PublicFunctionUrl' => {
          'Type' => 'AWS::Lambda::Url',
          'Properties' => {
            'AuthType' => 'NONE'
          }
        },
        'PublicPermission' => {
          'Type' => 'AWS::Lambda::Permission',
          'Properties' => {
            'Action' => 'lambda:InvokeFunctionUrl',
            'Principal' => '*'
          }
        },
        'PublicQueuePolicy' => {
          'Type' => 'AWS::SQS::QueuePolicy',
          'Properties' => {
            'PolicyDocument' => {
              'Version' => '2012-10-17',
              'Statement' => [
                {
                  'Effect' => 'Allow',
                  'Principal' => '*',
                  'Action' => 'sqs:SendMessage',
                  'Resource' => '*'
                }
              ]
            }
          }
        }
      }
    }
  end

  describe '.audit_template' do
    it 'marks a fully hardened CloudFormation template as compliant with 100% score' do
      report = described_class.audit_template(
        compliant_template,
        application_name: 'payments-core',
        stage: 'prod',
        region: 'ap-northeast-1'
      )

      expect(report.compliant?).to be(true)
      expect(report.compliant?(strict: true)).to be(true)
      expect(report.failed_count).to eq(0)
      expect(report.warning_count).to eq(0)
      expect(report.passed_count).to be >= 10
      expect(report.compliance_score).to eq(100.0)
      expect(report.frameworks).to eq(['CIS AWS Foundations Benchmark v3.0', 'PCI-DSS v4.0'])
      expect(report.category_summary.values.map { |c| c['status'] }).to all(eq('PASS'))
    end

    it 'detects violations across encryption, logging, least privilege, and public access with remediation' do
      report = described_class.audit_template(
        non_compliant_template,
        application_name: 'legacy-app',
        stage: 'prod',
        region: 'ap-northeast-1'
      )

      expect(report.compliant?).to be(false)
      failed_rule_ids = report.failed_findings.map(&:rule_id).uniq

      expect(failed_rule_ids).to include(
        'COMP-ENC-001',
        'COMP-ENC-002',
        'COMP-ENC-003',
        'COMP-ENC-004',
        'COMP-LOG-001',
        'COMP-LOG-002',
        'COMP-LOG-004',
        'COMP-IAM-001',
        'COMP-IAM-002',
        'COMP-IAM-003',
        'COMP-IAM-004',
        'COMP-PUB-001',
        'COMP-PUB-002',
        'COMP-PUB-003',
        'COMP-PUB-004'
      )

      # Every failed finding provides concrete remediation and valid Diagnostic code
      report.failed_findings.each do |finding|
        expect(finding.remediation).not_to be_empty
        expect(finding.standards).not_to be_empty
        diag = finding.to_diagnostic
        expect(diag).to be_a(Veltrunode::Diagnostics::Diagnostic)
        expect(diag.severity).to eq(:error)
        expect(diag.suggested_action).to eq(finding.remediation)
      end

      # All four control domains report FAIL
      expect(report.category_summary['encryption']['status']).to eq('FAIL')
      expect(report.category_summary['logging']['status']).to eq('FAIL')
      expect(report.category_summary['least_privilege']['status']).to eq('FAIL')
      expect(report.category_summary['public_access']['status']).to eq('FAIL')
    end

    it 'filters checks by standard (cis vs pci-dss)' do
      cis_report = described_class.audit_template(non_compliant_template, standard: 'cis')
      expect(cis_report.frameworks).to eq(['CIS AWS Foundations Benchmark v3.0'])
      expect(cis_report.findings).to all(satisfy { |f| f.frameworks.include?('cis') })

      pci_report = described_class.audit_template(non_compliant_template, standard: 'pci-dss')
      expect(pci_report.frameworks).to eq(['PCI-DSS v4.0'])
      expect(pci_report.findings).to all(satisfy { |f| f.frameworks.include?('pci-dss') })
    end

    it 'raises ArgumentError for unsupported standard' do
      expect { described_class.audit_template(compliant_template, standard: 'iso-99999') }
        .to raise_error(ArgumentError, /Unsupported compliance standard/)
    end
  end

  describe '.audit_application' do
    it 'compiles a Veltrunode Application and audits the generated CloudFormation template' do
      app = Veltrunode.parse(<<~RUBY)
        Veltrunode.application 'fintech-api' do
          aws region: 'ap-northeast-1', account: '123456789012'
          stage :staging

          defaults do
            logs retention_days: 365
          end

          function :checkout do
            handler 'functions/checkout.handler'
            runtime 'ruby3.3'
            function_url auth_type: :none
            permit do
              allow actions: ['s3:*'], resources: ['arn:aws:s3:::fintech-bucket/*']
            end
          end
        end
      RUBY

      report = described_class.audit_application(app)
      expect(report.application_name).to eq('fintech-api')
      expect(report.stage).to eq('staging')
      expect(report.compliant?).to be(false)

      failed_ids = report.failed_findings.map(&:rule_id)
      expect(failed_ids).to include('COMP-IAM-001', 'COMP-PUB-003')
      expect(report.passed_findings.map(&:rule_id)).to include('COMP-LOG-001', 'COMP-LOG-002')
    end
  end

  describe Veltrunode::Compliance::MarkdownReporter do
    it 'renders a complete audit report with summary, control domains, remediation, and passed evidence' do
      report = Veltrunode::Compliance.audit_template(
        non_compliant_template,
        application_name: 'med-records',
        stage: 'prod',
        region: 'ap-northeast-1',
        audited_at: '2026-12-18T12:00:00Z'
      )

      md = described_class.render(report)
      expect(md).to include('# Veltrunode Security Compliance Audit Report')
      expect(md).to include('`med-records`')
      expect(md).to include('**NON-COMPLIANT** (`FAIL`)')
      expect(md).to include('## 2. Compliance Summary by Control Domain')
      expect(md).to include('| Encryption |')
      expect(md).to include('| Logging & Retention |')
      expect(md).to include('| Least Privilege IAM |')
      expect(md).to include('| Public Access Blocking |')
      expect(md).to include('## 3. Findings & Remediation Guidance')
      expect(md).to include('COMP-ENC-001')
      expect(md).to include('CIS 2.1.1, PCI-DSS 3.5.1')
      expect(md).to include('**Remediation**:')
      expect(md).to include('## 4. Passed Controls (Audit Evidence)')
    end
  end

  describe Veltrunode::Compliance::PdfReporter do
    it 'generates a structurally valid multi-page PDF 1.4 binary with accurate xref offsets and remediation text' do
      report = Veltrunode::Compliance.audit_template(
        non_compliant_template,
        application_name: 'bank-ledger',
        stage: 'prod',
        region: 'ap-northeast-1',
        audited_at: '2026-12-18T12:00:00Z'
      )

      pdf = described_class.render(report)
      expect(pdf.encoding).to eq(Encoding::BINARY)
      expect(pdf).to start_with("%PDF-1.4\n")
      expect(pdf).to end_with("%%EOF\n")

      # Verify xref table offsets point accurately to every object declaration
      startxref_match = pdf.match(/startxref\n(\d+)\n%%EOF\n\z/)
      expect(startxref_match).not_to be_nil
      xref_pos = startxref_match[1].to_i
      expect(pdf.byteslice(xref_pos, 4)).to eq('xref')

      xref_section = pdf.byteslice(xref_pos..)
      entry_offsets = xref_section.scan(/^(\d{10}) 00000 n $/).flatten.map(&:to_i)
      expect(entry_offsets).not_to be_empty
      entry_offsets.each_with_index do |offset, idx|
        obj_id = idx + 1
        expect(pdf.byteslice(offset, 20)).to start_with("#{obj_id} 0 obj\n")
      end

      # Multi-page report pagination check (15+ findings span multiple A4 pages)
      count_match = pdf.match(%r{/Type /Pages /Kids \[[^\]]+\] /Count (\d+)})
      expect(count_match).not_to be_nil
      page_count = count_match[1].to_i
      expect(page_count).to be >= 2
      expect(pdf).to include("Page 1 of #{page_count}")
      expect(pdf).to include("Page #{page_count} of #{page_count}")

      # Audit content and remediation suggestions are embedded in the PDF streams
      expect(pdf).to include('Veltrunode Security Compliance Audit Report')
      expect(pdf).to include('NON-COMPLIANT')
      expect(pdf).to include('bank-ledger')
      expect(pdf).to include('COMP-IAM-001')
      expect(pdf).to include('Remediation:')
    end

    it 'escapes PDF special characters safely when rendering arbitrary messages' do
      tmpl = {
        'Resources' => {
          'WeirdLog' => {
            'Type' => 'AWS::Logs::LogGroup',
            'Properties' => { 'LogGroupName' => '/aws/lambda/test(1)\\path' }
          }
        }
      }
      report = Veltrunode::Compliance.audit_template(tmpl, application_name: 'app(prod)\\v1')
      pdf = described_class.render(report)

      expect(pdf).to start_with("%PDF-1.4\n")
      expect(pdf).to include('app\\(prod\\)\\\\v1')
      expect(pdf).to end_with("%%EOF\n")
    end
  end

  describe 'CLI integration (veltrunode compliance)' do
    let(:stdout) { StringIO.new }
    let(:stderr) { StringIO.new }

    before do
      allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
      allow($stdout).to receive(:print) { |val| stdout.print(val) }
      allow($stdout).to receive(:flush)
      allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
    end

    def run_cli(args)
      stdout.truncate(0)
      stdout.rewind
      stderr.truncate(0)
      stderr.rewind
      Veltrunode::CLI::Router.run(args)
    end

    it 'audits a compliant CloudFormation template file and writes Markdown and PDF reports' do
      Dir.mktmpdir do |tmpdir|
        tmpl_path = File.join(tmpdir, 'template.yml')
        md_path = File.join(tmpdir, 'audit', 'report.md')
        pdf_path = File.join(tmpdir, 'audit', 'report.pdf')
        File.write(tmpl_path, YAML.dump(compliant_template))

        code_md = run_cli(['compliance', 'report', '--template', tmpl_path, '--output', md_path])
        expect(code_md).to eq(0)
        expect(File.exist?(md_path)).to be(true)
        expect(File.read(md_path)).to include('**COMPLIANT** (`PASS`)')
        expect(stdout.string).to include('Overall Status:    COMPLIANT')

        code_pdf = run_cli(['compliance', 'report', '--template', tmpl_path, '-o', pdf_path])
        expect(code_pdf).to eq(0)
        expect(File.exist?(pdf_path)).to be(true)
        pdf_bytes = File.binread(pdf_path)
        expect(pdf_bytes).to start_with("%PDF-1.4\n")
        expect(pdf_bytes).to include('COMPLIANT')
      end
    end

    it 'writes audit report artifact and exits with code 8 when violations exist' do
      Dir.mktmpdir do |tmpdir|
        tmpl_path = File.join(tmpdir, 'insecure.yml')
        pdf_path = File.join(tmpdir, 'findings.pdf')
        File.write(tmpl_path, YAML.dump(non_compliant_template))

        code = run_cli(['compliance', 'check', '--template', tmpl_path, '--output', pdf_path])
        expect(code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
        expect(File.exist?(pdf_path)).to be(true)
        expect(File.binread(pdf_path)).to start_with("%PDF-1.4\n")
        expect(stdout.string).to include('NON-COMPLIANT')
        expect(stdout.string).to include('Remediation:')
      end
    end

    it 'outputs Markdown directly to stdout when --report-format markdown is passed without --output' do
      Dir.mktmpdir do |tmpdir|
        tmpl_path = File.join(tmpdir, 'template.yml')
        File.write(tmpl_path, YAML.dump(compliant_template))

        code = run_cli(['compliance', 'report', '--template', tmpl_path, '--report-format', 'markdown'])
        expect(code).to eq(0)
        expect(stdout.string).to include('# Veltrunode Security Compliance Audit Report')
        expect(stdout.string).to include('## 4. Passed Controls (Audit Evidence)')
      end
    end

    it 'outputs structured JSON conforming to the common CLI JSON schema' do
      Dir.mktmpdir do |tmpdir|
        tmpl_path = File.join(tmpdir, 'insecure.yml')
        md_path = File.join(tmpdir, 'report.md')
        File.write(tmpl_path, YAML.dump(non_compliant_template))

        code = run_cli([
                         'compliance', 'check',
                         '--template', tmpl_path,
                         '--standard', 'pci-dss',
                         '--output', md_path,
                         '--format', 'json'
                       ])
        expect(code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)

        parsed = JSON.parse(stderr.string)
        expect(parsed.keys).to contain_exactly('command', 'status', 'diagnostics', 'data')
        expect(parsed['command']).to eq('compliance')
        expect(parsed['status']).to eq('error')
        expect(parsed['diagnostics']).not_to be_empty
        expect(parsed['data']['compliant']).to be(false)
        expect(parsed['data']['standard']).to eq('pci-dss')
        expect(parsed['data']['report_path']).to eq(File.expand_path(md_path))
        expect(parsed['data']['report_format']).to eq('markdown')
      end
    end

    it 'fails with exit code 8 under --strict when only warnings exist' do
      warn_only_template = {
        'Resources' => {
          'AppLogGroup' => {
            'Type' => 'AWS::Logs::LogGroup',
            'Properties' => {
              'LogGroupName' => '/aws/lambda/app',
              'RetentionInDays' => 30
            }
          }
        }
      }

      Dir.mktmpdir do |tmpdir|
        tmpl_path = File.join(tmpdir, 'warn.yml')
        File.write(tmpl_path, YAML.dump(warn_only_template))

        expect(run_cli(['compliance', 'check', '--template', tmpl_path])).to eq(0)
        expect(run_cli(['compliance', 'check', '--template', tmpl_path, '--strict'])).to eq(8)
      end
    end

    it 'returns exit code 2 when PDF format is requested without --output or template is missing' do
      Dir.mktmpdir do |tmpdir|
        tmpl_path = File.join(tmpdir, 'template.yml')
        File.write(tmpl_path, YAML.dump(compliant_template))

        code_pdf = run_cli(['compliance', 'report', '--template', tmpl_path, '--report-format', 'pdf'])
        expect(code_pdf).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
        expect(stderr.string).to include('--output')

        code_missing = run_cli(['compliance', 'check', '--template', File.join(tmpdir, 'missing.yml')])
        expect(code_missing).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
        expect(stderr.string).to include('not found')
      end
    end

    it 'lists compliance command in both text and json help output' do
      expect(run_cli(['--help'])).to eq(0)
      expect(stdout.string).to include('compliance [check|report]')
      expect(stdout.string).to include('--standard <name>')

      expect(run_cli(%w[--help --format json])).to eq(0)
      commands = JSON.parse(stdout.string)['data']['commands']
      expect(commands.map { |c| c['name'] }).to include('compliance [check|report]')
    end
  end
end
