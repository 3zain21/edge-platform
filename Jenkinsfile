// Build producer and consumer images, push them to Harbor, then write the new tag into Git.
// Argo CD sees that commit and deploys it. Jenkins never touches the cluster itself.
pipeline {
  agent {
    kubernetes {
      yaml '''
apiVersion: v1
kind: Pod
spec:
  nodeSelector:                          # build pods run on the control plane; the 1 GB workers are too small
    node-role.kubernetes.io/control-plane: ""
  tolerations:
    - { key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule }
  containers:
    # Kaniko must run once per container, so there is one container per image
    - name: kaniko-producer
      image: gcr.io/kaniko-project/executor:v1.23.2-debug
      command: ['/busybox/cat']
      tty: true
      resources:
        requests: { memory: 128Mi }
        limits: { memory: 768Mi }
      volumeMounts:
        - { name: harbor-push, mountPath: /kaniko/.docker }
    - name: kaniko-consumer
      image: gcr.io/kaniko-project/executor:v1.23.2-debug
      command: ['/busybox/cat']
      tty: true
      resources:
        requests: { memory: 128Mi }
        limits: { memory: 768Mi }
      volumeMounts:
        - { name: harbor-push, mountPath: /kaniko/.docker }
    - name: git
      image: alpine/git:latest
      command: ['cat']
      tty: true
  volumes:
    - name: harbor-push                  # Harbor login, created by Ansible (jenkins/secrets.yaml.j2)
      secret:
        secretName: harbor-push
        items:
          - { key: .dockerconfigjson, path: config.json }
'''
    }
  }

  environment {
    TAG = "${env.GIT_COMMIT ? env.GIT_COMMIT.take(7) : env.BUILD_NUMBER}"   // tag = commit id, never "latest"
    // REGISTRY_ADDRESS is a global variable set by Jenkins configuration (jenkins/values.yaml.j2)
  }

  stages {
    stage('Skip our own commits') {
      steps {
        container('git') {
          script {
            sh "git config --global --add safe.directory '*'"
            def msg = sh(script: 'git log -1 --pretty=%B', returnStdout: true)
            // The last stage commits the new tag with [skip ci]; without this check it would loop forever
            env.SKIP_BUILD = msg.contains('[skip ci]') ? 'true' : 'false'
            echo "commit ${TAG}, skip build: ${env.SKIP_BUILD}"
          }
        }
      }
    }

    stage('Build and push images') {
      when { expression { env.SKIP_BUILD == 'false' } }
      steps {
        container('kaniko-producer') {
          sh '''
            /kaniko/executor \
              --context=dir://$WORKSPACE/apps/producer \
              --dockerfile=$WORKSPACE/apps/producer/Dockerfile \
              --destination=$REGISTRY_ADDRESS/library/producer:$TAG \
              --insecure --skip-tls-verify
          '''
        }
        container('kaniko-consumer') {
          sh '''
            /kaniko/executor \
              --context=dir://$WORKSPACE/apps/consumer \
              --dockerfile=$WORKSPACE/apps/consumer/Dockerfile \
              --destination=$REGISTRY_ADDRESS/library/consumer:$TAG \
              --insecure --skip-tls-verify
          '''
        }
      }
    }

    stage('Write new tag to Git') {
      when { expression { env.SKIP_BUILD == 'false' } }
      steps {
        container('git') {
          withCredentials([usernamePassword(credentialsId: 'gitea-creds',
                                            usernameVariable: 'GIT_USER', passwordVariable: 'GIT_PASS')]) {
            sh '''
              set -e
              F=gitops/edge/kustomization.yaml
              for app in producer consumer; do
                sed -i -e "/name: $app\\$/,/newTag:/{s|newName: .*|newName: $REGISTRY_ADDRESS/library/$app|;s|newTag: .*|newTag: '$TAG'|}" $F
              done
              git config user.email jenkins@ci.local
              git config user.name jenkins
              git add $F
              if git diff --cached --quiet; then
                echo "tag already up to date"
              else
                git commit -m "ci: deploy $TAG [skip ci]"
                REPO=$(echo "$GIT_URL" | sed "s|://|://$GIT_USER:$GIT_PASS@|")
                git push "$REPO" HEAD:main
              fi
            '''
          }
        }
      }
    }
  }
}
