import type {
  CommitmentDto,
  CommitmentListDto,
  CommitmentStatus,
  CreateCommitmentInputDto,
  UpdateCommitmentInputDto,
} from '@bridge/types';
import { getDesktopBridge } from './bridge';

export const commitmentsAdapter = {
  list(status?: CommitmentStatus): Promise<CommitmentListDto> {
    return getDesktopBridge().commitments.list(status);
  },
  create(input: CreateCommitmentInputDto): Promise<CommitmentDto> {
    return getDesktopBridge().commitments.create(input);
  },
  update(input: UpdateCommitmentInputDto): Promise<CommitmentDto> {
    return getDesktopBridge().commitments.update(input);
  },
  delete(
    commitmentId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ deleted: boolean }> {
    return getDesktopBridge().commitments.delete(commitmentId, connectionGen, expectedInstanceId);
  },
};
