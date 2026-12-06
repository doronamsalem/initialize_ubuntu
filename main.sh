# For first activation, execute the following:
# 1. echo -e '\n#my changes \nexport COUSTOM_CONFIGURATION_DIR=<permenent/path/to/initialize_ubuntu/> \nsource $COUSTOM_CONFIGURATION_DIR/main.sh' >> ~/.bashrc
#    change: <permenent/path/to/initialize_ubuntu/dir>
# 2. export first_initialize=true && bash $COUSTOM_CONFIGURATION_DIR/main.sh
# 3. start new shell session

#!/bin/bash

#useful aliases
alias vpnout='f5fpc -o'
alias c='clear'
alias context='kubectl config use-context'
alias namespace='kubectl config set-context --current --namespace'
alias get-contexts='kubectl config get-contexts'

source <(kubectl completion bash)
alias k='kubectl'
complete -F __start_kubectl k

# git shortcut
alias ga='git add'
alias gc='git commit -m'
alias gp='git push'
alias gs='git status'
alias gb='git branch'
alias gch="git checkout"
alias gitlog="git log --oneline"
alias reset='git reset HEAD~1'
alias clone="git clone"
alias pull="git pull"

# auto git add, commit, push script
lazyManWork=$(find $COUSTOM_CONFIGURATION_DIR -type f -name git_shortcut.sh)
alias gitit='source ${lazyManWork}'

## change layout script bind to f10 key
#changeLayout=$(find $COUSTOM_CONFIGURATION_DIR -type f -name change_layout.sh)
#bind '"\e[21~":"source ${changeLayout}\n"'

# softwares installations
softwares_installations=$(find $COUSTOM_CONFIGURATION_DIR -type f -name softwares.sh)
bash ${softwares_installations}
