#!/bin/bash

# 显示当前正在使用的内核版本
echo "当前使用的内核版本是："
uname -r
echo ""

# 列出所有安装的内核版本，排除当前正在使用的内核版本
installed_kernels=$(dpkg --list | grep linux-image | awk '{ print $2 }' | grep -v $(uname -r))

echo "已安装的内核版本："
echo "${installed_kernels}"
echo ""

# 检查并删除内核及其依赖包
for kernel in ${installed_kernels}; do
  # 使用apt rdepends列出每个内核的依赖，并只提取|Depends:后面的包名
  echo "内核 ${kernel} 的依赖包："
  depends=$(apt rdepends ${kernel} | grep '|Depends:' | sed 's/.*|Depends: //')
  if [ -z "${depends}" ]; then
    echo "无依赖关系。"
  else
    echo "${depends}"
  fi

  read -p "是否删除内核 ${kernel} 及其所有依赖包？(y/n): " confirm
  if [[ ${confirm} == "y" ]]; then
    echo "正在删除内核：${kernel} 及其依赖..."
    sudo apt remove --purge -y ${kernel} $(echo ${depends})
    sudo apt-get -y autoremove
    echo "删除完成。"
  else
    echo "跳过 ${kernel}..."
  fi
done

# 更新引导
echo "更新引导..."
sudo update-grub

echo "删除ubuntu自带的intel无线网卡驱动"
ls /lib/firmware/ -alh | grep iwlwifi
sudo rm /lib/firmware/iwlwifi-*.ucode
sudo rm /lib/firmware/iwlwifi-*.ucode.zst

echo "清除1天前的系统日志"
sudo journalctl --vacuum-time=1d

echo "清除APT缓存"
sudo apt clean

echo "执行SSD Trim操作"
fstrim --all -v

echo "所有操作已完成。"
